#!/usr/bin/env python3
"""extract-db-objects - index the database objects defined in debee migration files.

Reads the migration files of the current folder (NNN_*.sql, the 9N_*.sql post-update scripts and
999-examples.sql) and every .sql file under DBADHOCDIRECTORY, splits them into SQL statements and
records every CREATE / ALTER / DROP of a schema, table, view, materialized view, index, function,
procedure or trigger with its file and line range. An object's changes are its revisions. Calls of
start_version_update / stop_version_update mark the versions (releases) of the database; a version
may span several files, and every revision made inside one belongs to it.

An object keeps its history across renames: ALTER ... RENAME TO / SET SCHEMA (and ALTER SCHEMA ...
RENAME TO) continue it under the new name, triggers and indexes follow their table. Drop-and-create
is linked by directives in a comment above the statement (or after it, on its last line):
  -- debee:continues app.create_document(text)      on a CREATE: the same object, new name or signature
  -- debee:continued-by app.create_personal_document  on a DROP: the same link from the other side
  -- debee:replaces app.document_tag, app.document_category   a different object took over (linked only)
  -- debee:replaced-by app.create_entity             on a DROP: the same from the other side
  -- debee:ignore                                    leave the statement out of the history

  python extract-db-objects.py --format json --output db-objects.json   # report: json, csv, markdown, html
  python extract-db-objects.py --list auth.get_user                     # revisions of one object
  python extract-db-objects.py --show auth.get_user --at 2              # SQL of one revision (default: latest)
  python extract-db-objects.py --diff auth.get_user --from v9 --to v23  # compare two points
  python extract-db-objects.py --changes v23                            # objects one version changed

Points: N / -N (revision), @NNN (as of migration NNN), vX or vX:component (as of the end of version X).

The SQL is never copied into the index: revisions point into the files and are cut out when shown or
compared. Parsed files are cached in .debee/objects-cache.json by content hash, so only changed files
are parsed again. --diff opens the tool in DBDIFFTOOL (environment, .debee.env or debee.env), e.g.
  DBDIFFTOOL=WinMergeU.exe /e /u /dl {left_title} /dr {right_title} {left} {right}
  DBDIFFTOOL=code --diff {left} {right}
and prints a unified diff when it is not set.

Requires Python 3.7+, standard library only.
"""

import argparse
import csv
import difflib
import hashlib
import html
import io
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path
from typing import Dict, List, Optional, Tuple

# --- Constants -------------------------------------------------------------

PARSER_VERSION = 4  # bump when parsing changes: invalidates every cached file

MIGRATION_FILE_PATTERN = re.compile(r'^(\d{3})_.*\.sql$', re.IGNORECASE)
POST_UPDATE_FILE_PATTERN = re.compile(r'^9(\d)_.*\.sql$', re.IGNORECASE)
EXAMPLES_FILE_NAME = '999-examples.sql'

ADHOC_DIRECTORY_VARIABLE = 'DBADHOCDIRECTORY'
DIFF_TOOL_VARIABLE = 'DBDIFFTOOL'
ENV_FILE_NAMES = ('.debee.env', 'debee.env')  # the first file that sets a variable wins

CACHE_DIRECTORY = Path('.debee')
CACHE_FILE_NAME = 'objects-cache.json'
TEMPLATE_PATH = Path('debee') / 'version_table_template.html'
DIFF_TEMP_DIRECTORY_NAME = 'debee-diff'
DIFF_TEMP_MAX_AGE_SECONDS = 24 * 60 * 60

DEFAULT_SCHEMA = 'public'
SEARCH_PATH_USER_ENTRY = '$user'

# Version markers: the functions of the version management (positional arguments in order)
START_VERSION_FUNCTION = 'start_version_update'
STOP_VERSION_FUNCTION = 'stop_version_update'
VERSION_FUNCTION_ARGUMENTS = {
    START_VERSION_FUNCTION: ('_version', '_title', '_description', '_component'),
    STOP_VERSION_FUNCTION: ('_version', '_component'),
}
DEFAULT_COMPONENT = 'main'

# Directives: -- debee:<name> [object, ...] in a comment of the statement they describe
DIRECTIVE_PREFIX = 'debee:'
CONTINUES_DIRECTIVE = 'continues'
CONTINUED_BY_DIRECTIVE = 'continued-by'
REPLACES_DIRECTIVE = 'replaces'
REPLACED_BY_DIRECTIVE = 'replaced-by'
IGNORE_DIRECTIVE = 'ignore'
LINK_DIRECTIVES = (CONTINUES_DIRECTIVE, CONTINUED_BY_DIRECTIVE, REPLACES_DIRECTIVE, REPLACED_BY_DIRECTIVE)
DIRECTIVE_NAMES = LINK_DIRECTIVES + (IGNORE_DIRECTIVE,)

DOLLAR_QUOTE_PATTERN = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*)?\$')
TYPE_MODIFIER_PATTERN = re.compile(r'\s*\(.*?\)')
ARRAY_SUFFIX_PATTERN = re.compile(r'^(.*?)((?:\s*\[\s*\d*\s*\])*)$')  # int[], int[3][], int []: all one array type
FILE_NAME_UNSAFE_PATTERN = re.compile(r'[<>:"/\\|?*]')

# CREATE modifiers that may stand between CREATE [OR REPLACE] and the object kind
CREATE_MODIFIERS = {'temp', 'temporary', 'unlogged', 'global', 'local', 'recursive',
                    'materialized', 'unique', 'constraint'}
TEMPORARY_MODIFIERS = {'temp', 'temporary'}
ARGUMENT_MODES = {'in', 'out', 'inout', 'variadic'}
DDL_VERBS = {'create', 'alter', 'drop'}
PLPGSQL_STATEMENT_STARTERS = {'begin', 'then', 'else', 'loop'}  # a DDL verb after one of these starts a statement

# First words of multi-word type names: an argument starting with one has no name
MULTI_WORD_TYPE_STARTS = {'double', 'character', 'char', 'bit', 'timestamp', 'time', 'interval', 'national'}

TYPE_ALIASES = {
    'int': 'integer', 'int4': 'integer', 'int8': 'bigint', 'int2': 'smallint',
    'bool': 'boolean', 'varchar': 'character varying', 'char': 'character', 'bpchar': 'character',
    'float': 'double precision', 'float8': 'double precision', 'float4': 'real', 'decimal': 'numeric',
    'timestamp': 'timestamp without time zone', 'timestamptz': 'timestamp with time zone',
    'time': 'time without time zone', 'timetz': 'time with time zone',
}

# --- Models ----------------------------------------------------------------


class ObjectType(str, Enum):
    SCHEMA = 'schema'
    TABLE = 'table'
    VIEW = 'view'
    MATERIALIZED_VIEW = 'materialized view'
    INDEX = 'index'
    FUNCTION = 'function'
    PROCEDURE = 'procedure'
    TRIGGER = 'trigger'


class Operation(str, Enum):
    CREATE = 'CREATE'
    CREATE_OR_REPLACE = 'CREATE_OR_REPLACE'
    ALTER = 'ALTER'
    DROP = 'DROP'


class Source(str, Enum):
    MIGRATION = 'migration'
    ADHOC = 'ad-hoc'


ROUTINE_TYPES = (ObjectType.FUNCTION, ObjectType.PROCEDURE)
CREATE_OPERATIONS = (Operation.CREATE, Operation.CREATE_OR_REPLACE)
RELATION_TYPES = (ObjectType.TABLE, ObjectType.VIEW, ObjectType.MATERIALIZED_VIEW)  # may carry triggers and indexes


class ExtractError(Exception):
    """A problem the user has to fix (unknown object, bad revision, unreadable file)."""


@dataclass
class Token:
    kind: str  # word (unquoted, lower-cased), quoted, string, number, body ($$...$$), punct
    text: str
    line: int


@dataclass
class Statement:
    tokens: List[Token]
    start_line: int
    end_line: int
    directives: List[Tuple[int, str]] = field(default_factory=list)  # (line, text after 'debee:')


@dataclass
class ObjectReference:
    """An object named by a rename or a directive."""
    schema: str
    object_name: str
    table_name: Optional[str] = None  # triggers
    signature: Optional[Tuple[str, ...]] = None  # routines; None = not given
    procedure_signature: Optional[Tuple[str, ...]] = None  # the same with OUT arguments: they count for procedures


@dataclass
class LinkDirective:
    """A continues / continued-by / replaces / replaced-by directive of a statement."""
    name: str
    targets: List[ObjectReference]
    line: int


@dataclass
class ObjectChange:
    """One statement's effect on one object, as parsed from one file."""
    object_type: ObjectType
    schema: str
    object_name: str
    operation: Operation
    start_line: int
    end_line: int
    signature: Optional[Tuple[str, ...]] = None  # routines: argument types; None = no argument list
    table_name: Optional[str] = None  # triggers: the table they are defined on
    rename_to: Optional[ObjectReference] = None  # ALTER ... RENAME TO / SET SCHEMA: the new name
    on_table: Optional[str] = None  # indexes: their table (in the index's schema)
    links: List[LinkDirective] = field(default_factory=list)


@dataclass
class VersionMarker:
    """A start_version_update / stop_version_update call, as parsed from one file."""
    function_name: str  # START_VERSION_FUNCTION or STOP_VERSION_FUNCTION
    version: str
    component: str
    line: int
    title: Optional[str] = None


@dataclass
class ParsedFile:
    changes: List[ObjectChange]
    markers: List[VersionMarker]
    warnings: List[Tuple[int, str]] = field(default_factory=list)  # (line, message): misplaced directives


@dataclass(eq=False)  # identity: equal only to itself, hashable
class SqlFile:
    path: Path
    file_name: str  # as reported: the name of a migration, the relative path of an ad-hoc script
    source: Source
    migration_number: Optional[int] = None  # NNN of NNN_*.sql


Position = Tuple[int, int]  # (index of the file in run order, line): orders everything that runs


@dataclass(eq=False)  # identity: equal only to itself, hashable
class Release:
    """One version of the database: from its start_version_update to its stop_version_update, or to
    the next start of the same component when the stop is missing. May span several files."""
    component: str
    version: str
    title: Optional[str]
    start_file: SqlFile
    start_line: int
    start_position: Position
    end_position: Optional[Position] = None  # set when it ends, or at the end of the migrations
    end_file: Optional[SqlFile] = None  # where it ended; None when it never did
    end_line: Optional[int] = None
    stopped: bool = False  # False: closed by the next start, or still open


@dataclass(eq=False)  # identity: equal only to itself, hashable
class ObjectRevision:
    number: int
    sql_file: SqlFile
    change: ObjectChange
    position: Position = (0, 0)
    release: Optional[Release] = None
    origin: Optional['ObjectRevision'] = None  # set on a copy: the revision of the object it continues


# What a revision changed: (type, schema, name, table, signature); the signature only for routines
Identity = Tuple[str, str, str, str, Optional[Tuple[str, ...]]]


@dataclass
class Transition:
    """Where an object's line changed identity (rename, continues): revisions at or before
    `position` belong to `from_identity` when walking back from `to_identity`."""
    position: Position
    from_identity: Identity
    to_identity: Identity


@dataclass(eq=False)  # identity: equal only to itself, hashable
class ObjectLink:
    """source continues as / is replaced by target, stated at (or caused by) revision."""
    kind: str  # CONTINUES_DIRECTIVE or REPLACES_DIRECTIVE, read as "target <kind> source"
    source: 'DbObject'
    target: 'DbObject'
    revision: ObjectRevision
    source_signature: Optional[Tuple[str, ...]] = None
    cause: Optional[str] = None  # None: a directive; 'rename', 'table rename', 'schema rename'


@dataclass(eq=False)  # identity: equal only to itself, hashable
class DbObject:
    object_type: ObjectType
    schema: str
    object_name: str
    table_name: Optional[str] = None
    revisions: List[ObjectRevision] = field(default_factory=list)
    last_revision: Optional[ObjectRevision] = None  # the definition in effect (see add_revision)
    live_overloads: Dict[Optional[Tuple[str, ...]], ObjectRevision] = field(default_factory=dict, repr=False)
    moved: bool = False  # renamed away: the name holds no object until it is created again
    transitions: List[Transition] = field(default_factory=list, repr=False)
    predecessors: List[ObjectLink] = field(default_factory=list, repr=False)  # it continues / replaces these
    successors: List[ObjectLink] = field(default_factory=list, repr=False)  # these continue / replace it

    @property
    def display_name(self) -> str:
        return format_object_name(self.object_type, self.schema, self.object_name, self.table_name)

    @property
    def is_live(self) -> bool:
        if self.moved or self.last_revision is None:
            return False
        if self.object_type in ROUTINE_TYPES:
            return bool(self.live_overloads)
        return self.last_revision.change.operation is not Operation.DROP


@dataclass(eq=False)  # identity: equal only to itself, hashable
class PendingLink:
    """A continued-by / replaced-by whose object doesn't exist yet: linked when it is created."""
    name: str
    source: DbObject
    source_signature: Optional[Tuple[str, ...]]
    reference: ObjectReference
    revision: ObjectRevision


@dataclass
class ProjectIndex:
    sql_files: List[SqlFile]
    objects: Dict[tuple, DbObject]
    releases: List[Release]  # in start order
    warnings: List[str] = field(default_factory=list)  # file:line: message

    @property
    def has_components(self) -> bool:
        """More than one component: labels need the component to be unambiguous."""
        return len({release.component for release in self.releases}) > 1


# --- Helpers ---------------------------------------------------------------


def format_object_name(object_type: ObjectType, schema: str, object_name: str, table_name: Optional[str]) -> str:
    if table_name:
        return f'{schema}.{table_name}.{object_name}'
    if object_type is ObjectType.SCHEMA:
        return object_name
    return f'{schema}.{object_name}'


def get_change_identity(change: ObjectChange) -> Identity:
    signature = change.signature if change.object_type in ROUTINE_TYPES else None
    return change.object_type.value, change.schema, change.object_name, change.table_name or '', signature


def get_renamed_identity(change: ObjectChange) -> Identity:
    """The identity a RENAME TO / SET SCHEMA change gives its object."""
    new_name = change.rename_to
    signature = change.signature if change.object_type in ROUTINE_TYPES else None
    return (change.object_type.value, new_name.schema, new_name.object_name, new_name.table_name or '', signature)


def identity_matches(identity: Identity, tracked: Identity) -> bool:
    """Same object; a missing signature (DROP of all overloads, link without one) matches every overload."""
    return identity[:4] == tracked[:4] and (identity[4] is None or tracked[4] is None or identity[4] == tracked[4])


def format_identity(identity: Identity) -> str:
    object_type, schema, object_name, table_name, signature = identity
    name = format_object_name(ObjectType(object_type), schema, object_name, table_name or None)
    return name if signature is None else f'{name}({", ".join(signature)})'


def is_identifier_start(character: str) -> bool:
    return character.isalpha() or character == '_'


def is_identifier_character(character: str) -> bool:
    return character.isalnum() or character in '_$'


def scan_string(content: str, position: int, line: int, backslash_escapes: bool) -> Tuple[int, int, str]:
    """Scan a '...' literal starting at its opening quote; returns (end position, line, text)."""
    index = position + 1
    length = len(content)
    while index < length:
        character = content[index]
        if backslash_escapes and character == '\\':
            if index + 1 < length and content[index + 1] == '\n':
                line += 1
            index += 2
            continue
        if character == "'":
            if index + 1 < length and content[index + 1] == "'":
                index += 2
                continue
            return index + 1, line, content[position + 1:index]
        if character == '\n':
            line += 1
        index += 1
    return length, line, content[position + 1:]


def split_sql_statements(content: str, first_line: int = 1,
                         orphan_directives: Optional[List[Tuple[int, str]]] = None) -> List[Statement]:
    """Split SQL text into statements of tokens. Comments, string literals and psql backslash
    commands never produce statements; a dollar-quoted body is one 'body' token holding its text,
    so code inside function bodies is not parsed (DO blocks are, see parse_do_block).
    A '-- debee:' comment belongs to the statement after it, or to the statement it follows on the
    statement's last line; one with no statement after it goes to orphan_directives."""
    statements = []
    tokens = []
    directives = []
    line = first_line
    last_token_line = first_line
    position = 0
    length = len(content)

    def finish_statement(end_line: int) -> None:
        nonlocal tokens, directives
        if tokens:
            statements.append(Statement(tokens, tokens[0].line, end_line, directives))
            tokens = []
            directives = []

    while position < length:
        character = content[position]
        if character == '\n':
            line += 1
            position += 1
        elif character.isspace():
            position += 1
        elif content.startswith('--', position):
            newline = content.find('\n', position)
            end = length if newline < 0 else newline
            comment = content[position + 2:end].strip()
            if comment.lower().startswith(DIRECTIVE_PREFIX):
                directive = (line, comment[len(DIRECTIVE_PREFIX):].strip())
                if not tokens and statements and statements[-1].end_line == line:
                    statements[-1].directives.append(directive)  # drop table a;  -- debee:...
                else:
                    directives.append(directive)
            position = end
        elif content.startswith('/*', position):
            depth = 0
            while position < length:
                if content.startswith('/*', position):
                    depth += 1
                    position += 2
                elif content.startswith('*/', position):
                    depth -= 1
                    position += 2
                    if depth == 0:
                        break
                else:
                    if content[position] == '\n':
                        line += 1
                    position += 1
        elif character == '\\':
            # psql meta-command (\i, \set, \gset, \connect ...): ends the statement, runs to the end of the line
            finish_statement(line)
            newline = content.find('\n', position)
            position = length if newline < 0 else newline
        elif character == ';':
            finish_statement(line)
            position += 1
        elif character == "'":
            start_line = line
            position, line, text = scan_string(content, position, line, backslash_escapes=False)
            tokens.append(Token('string', text, start_line))
            last_token_line = line
        elif character == '"':
            start_line = line
            end = position + 1
            while end < length:
                if content[end] == '"':
                    if end + 1 < length and content[end + 1] == '"':
                        end += 2
                        continue
                    break
                if content[end] == '\n':
                    line += 1
                end += 1
            tokens.append(Token('quoted', content[position + 1:end].replace('""', '"'), start_line))
            position = end + 1
            last_token_line = line
        elif character == '$' and DOLLAR_QUOTE_PATTERN.match(content, position) \
                and not (position > 0 and is_identifier_character(content[position - 1])):
            tag = DOLLAR_QUOTE_PATTERN.match(content, position).group(0)
            body_end = content.find(tag, position + len(tag))
            end = length if body_end < 0 else body_end + len(tag)
            tokens.append(Token('body', content[position + len(tag):end - len(tag)], line))
            line += content.count('\n', position, end)
            position = end
            last_token_line = line
        elif is_identifier_start(character):
            end = position + 1
            while end < length and is_identifier_character(content[end]):
                end += 1
            word = content[position:end]
            if word in ('e', 'E') and end < length and content[end] == "'":
                start_line = line
                position, line, text = scan_string(content, end, line, backslash_escapes=True)
                tokens.append(Token('string', text, start_line))
            else:
                tokens.append(Token('word', word.lower(), line))
                position = end
            last_token_line = line
        elif character.isdigit():
            end = position + 1
            while end < length and (content[end].isdigit() or content[end] == '.'):
                end += 1
            tokens.append(Token('number', content[position:end], line))
            position = end
            last_token_line = line
        else:
            tokens.append(Token('punct', character, line))
            position += 1
            last_token_line = line

    finish_statement(last_token_line)
    if orphan_directives is not None:
        orphan_directives.extend(directives)
    return statements


class TokenCursor:
    """Reads the tokens of one statement from left to right."""

    def __init__(self, tokens: List[Token]):
        self.tokens = tokens
        self.position = 0

    def peek(self, offset: int = 0) -> Optional[Token]:
        index = self.position + offset
        return self.tokens[index] if index < len(self.tokens) else None

    def is_words(self, *words: str) -> bool:
        for offset, word in enumerate(words):
            token = self.peek(offset)
            if token is None or token.kind != 'word' or token.text != word:
                return False
        return True

    def accept_words(self, *words: str) -> bool:
        if not self.is_words(*words):
            return False
        self.position += len(words)
        return True

    def accept_punct(self, character: str) -> bool:
        token = self.peek()
        if token is not None and token.kind == 'punct' and token.text == character:
            self.position += 1
            return True
        return False

    def read_word(self) -> Optional[str]:
        token = self.peek()
        if token is None or token.kind != 'word':
            return None
        self.position += 1
        return token.text

    def read_identifier(self) -> Optional[str]:
        token = self.peek()
        if token is None or token.kind not in ('word', 'quoted'):
            return None
        self.position += 1
        return token.text

    def read_qualified_name(self) -> Optional[List[str]]:
        first = self.read_identifier()
        if first is None:
            return None
        parts = [first]
        while self.accept_punct('.'):
            part = self.read_identifier()
            if part is None:
                break
            parts.append(part)
        return parts

    def read_parenthesized(self) -> Optional[List[Token]]:
        """Tokens between a '(' at the cursor and its matching ')', or None when there is no '('."""
        if not self.accept_punct('('):
            return None
        depth = 1
        start = self.position
        while self.position < len(self.tokens):
            token = self.tokens[self.position]
            self.position += 1
            if token.kind == 'punct' and token.text == '(':
                depth += 1
            elif token.kind == 'punct' and token.text == ')':
                depth -= 1
                if depth == 0:
                    return self.tokens[start:self.position - 1]
        return self.tokens[start:]

    def skip_to_word(self, word: str) -> bool:
        """Move past the next word outside parentheses; False when the statement has none."""
        depth = 0
        while self.position < len(self.tokens):
            token = self.tokens[self.position]
            self.position += 1
            if token.kind == 'punct' and token.text == '(':
                depth += 1
            elif token.kind == 'punct' and token.text == ')':
                depth -= 1
            elif depth == 0 and token.kind == 'word' and token.text == word:
                return True
        return False


def split_qualified_name(parts: List[str], default_schema: str) -> Tuple[str, str]:
    if len(parts) >= 2:
        return parts[-2], parts[-1]
    return default_schema, parts[0]


def join_tokens(tokens: List[Token]) -> str:
    """Rebuild readable text from tokens: words separated by spaces, punctuation attached."""
    text = ''
    previous = None
    for token in tokens:
        attaches_left = token.kind == 'punct' and token.text in '.()[],'
        attaches_right = previous is not None and previous.kind == 'punct' and previous.text in '.(['
        if previous is not None and not attaches_left and not attaches_right:
            text += ' '
        text += token.text
        previous = token
    return text


def normalize_argument_type(argument_tokens: List[Token], object_type: ObjectType) -> str:
    """Reduce one routine argument to its type, or '' when it isn't part of the routine's identity."""
    for index, token in enumerate(argument_tokens):
        if (token.kind == 'word' and token.text == 'default') or (token.kind == 'punct' and token.text == '='):
            argument_tokens = argument_tokens[:index]
            break
    if not argument_tokens:
        return ''

    first = argument_tokens[0]
    if first.kind == 'word' and first.text in ARGUMENT_MODES:
        if first.text == 'out' and object_type is ObjectType.FUNCTION:
            return ''  # OUT arguments are not part of a function's identity
        argument_tokens = argument_tokens[1:]

    # Drop the argument name, if present
    if len(argument_tokens) > 1 and argument_tokens[0].kind in ('word', 'quoted') \
            and argument_tokens[0].text not in MULTI_WORD_TYPE_STARTS \
            and not (argument_tokens[1].kind == 'punct' and argument_tokens[1].text in '.(['):
        argument_tokens = argument_tokens[1:]

    type_name = TYPE_MODIFIER_PATTERN.sub('', join_tokens(argument_tokens))  # typmods don't matter
    type_name = re.sub(r'^pg_catalog\.', '', type_name)
    element_type, array_suffix = ARRAY_SUFFIX_PATTERN.match(type_name).groups()
    return TYPE_ALIASES.get(element_type, element_type) + '[]' * array_suffix.count('[')


def split_call_arguments(argument_list_tokens: List[Token]) -> List[List[Token]]:
    """The tokens of each argument of a parenthesized list, split at top-level commas."""
    arguments = [[]]
    depth = 0
    for token in argument_list_tokens:
        if token.kind == 'punct' and token.text in '([':
            depth += 1
        elif token.kind == 'punct' and token.text in ')]':
            depth -= 1
        elif token.kind == 'punct' and token.text == ',' and depth == 0:
            arguments.append([])
            continue
        arguments[-1].append(token)
    return arguments


def parse_signature(argument_list_tokens: List[Token], object_type: ObjectType) -> Tuple[str, ...]:
    types = (normalize_argument_type(argument, object_type) for argument in split_call_arguments(argument_list_tokens))
    return tuple(type_name for type_name in types if type_name)


def format_signature(signature: Optional[Tuple[str, ...]]) -> Optional[str]:
    return None if signature is None else ', '.join(signature)


def parse_create(cursor: TokenCursor, statement: Statement, default_schema: str) -> List[ObjectChange]:
    operation = Operation.CREATE_OR_REPLACE if cursor.accept_words('or', 'replace') else Operation.CREATE
    modifiers = set()
    while cursor.peek() is not None and cursor.peek().kind == 'word' and cursor.peek().text in CREATE_MODIFIERS:
        modifiers.add(cursor.read_word())
    kind = cursor.read_word()

    def change(object_type, schema, object_name, signature=None, table_name=None):
        return [ObjectChange(object_type, schema, object_name, operation, statement.start_line,
                             statement.end_line, signature, table_name)]

    if kind in ('table', 'view'):
        if modifiers & TEMPORARY_MODIFIERS:
            return []  # session-only, not a database object
        cursor.accept_words('if', 'not', 'exists')
        parts = cursor.read_qualified_name()
        if parts is None:
            return []
        if kind == 'table':
            object_type = ObjectType.TABLE
        else:
            object_type = ObjectType.MATERIALIZED_VIEW if 'materialized' in modifiers else ObjectType.VIEW
        return change(object_type, *split_qualified_name(parts, default_schema))

    if kind == 'index':
        cursor.accept_words('concurrently')
        cursor.accept_words('if', 'not', 'exists')
        if cursor.is_words('on'):
            return []  # unnamed index
        index_name = cursor.read_identifier()
        if index_name is None or not cursor.accept_words('on'):
            return []
        cursor.accept_words('only')
        table_parts = cursor.read_qualified_name()
        if table_parts is None:
            return []
        schema, table_name = split_qualified_name(table_parts, default_schema)
        index_change = change(ObjectType.INDEX, schema, index_name)  # an index lives in its table's schema
        index_change[0].on_table = table_name
        return index_change

    if kind in ('function', 'procedure'):
        object_type = ObjectType(kind)
        parts = cursor.read_qualified_name()
        if parts is None:
            return []
        argument_list = cursor.read_parenthesized()
        signature = None if argument_list is None else parse_signature(argument_list, object_type)
        return change(object_type, *split_qualified_name(parts, default_schema), signature=signature)

    if kind == 'trigger':
        trigger_name = cursor.read_identifier()
        if trigger_name is None or not cursor.skip_to_word('on'):
            return []
        table_parts = cursor.read_qualified_name()
        if table_parts is None:
            return []
        schema, table_name = split_qualified_name(table_parts, default_schema)
        return change(ObjectType.TRIGGER, schema, trigger_name, table_name=table_name)

    if kind == 'schema':
        cursor.accept_words('if', 'not', 'exists')
        cursor.accept_words('authorization')  # CREATE SCHEMA AUTHORIZATION role: the schema is named after the role
        schema_name = cursor.read_identifier()
        return [] if schema_name is None else change(ObjectType.SCHEMA, schema_name, schema_name)

    return []


def parse_drop(cursor: TokenCursor, statement: Statement, default_schema: str) -> List[ObjectChange]:
    materialized = cursor.accept_words('materialized')
    kind = cursor.read_word()
    if kind not in ('table', 'view', 'index', 'function', 'procedure', 'trigger', 'schema'):
        return []
    cursor.accept_words('concurrently')
    cursor.accept_words('if', 'exists')
    changes = []

    def add(object_type, schema, object_name, signature=None, table_name=None):
        changes.append(ObjectChange(object_type, schema, object_name, Operation.DROP, statement.start_line,
                                    statement.end_line, signature, table_name))

    if kind == 'trigger':
        trigger_name = cursor.read_identifier()
        if trigger_name is not None and cursor.accept_words('on'):
            table_parts = cursor.read_qualified_name()
            if table_parts is not None:
                schema, table_name = split_qualified_name(table_parts, default_schema)
                add(ObjectType.TRIGGER, schema, trigger_name, table_name=table_name)
        return changes

    while True:
        parts = cursor.read_qualified_name()
        if parts is None:
            break
        if kind == 'schema':
            add(ObjectType.SCHEMA, parts[-1], parts[-1])
        elif kind in ('function', 'procedure'):
            object_type = ObjectType(kind)
            argument_list = cursor.read_parenthesized()
            signature = None if argument_list is None else parse_signature(argument_list, object_type)
            add(object_type, *split_qualified_name(parts, default_schema), signature=signature)
        elif kind == 'view' and materialized:
            add(ObjectType.MATERIALIZED_VIEW, *split_qualified_name(parts, default_schema))
        else:
            add(ObjectType(kind), *split_qualified_name(parts, default_schema))
        if not cursor.accept_punct(','):
            break
    return changes


def parse_rename(cursor: TokenCursor, schema: str, object_name: str,
                 table_name: Optional[str] = None) -> Optional[ObjectReference]:
    """The new name after RENAME TO new / SET SCHEMA new; None for any other action."""
    if cursor.accept_words('rename', 'to'):
        new_name = cursor.read_identifier()
        return None if new_name is None else ObjectReference(schema, new_name, table_name)
    if cursor.accept_words('set', 'schema'):
        new_schema = cursor.read_identifier()
        return None if new_schema is None else ObjectReference(new_schema, object_name, table_name)
    return None


def parse_alter(cursor: TokenCursor, statement: Statement, default_schema: str) -> List[ObjectChange]:
    """ALTER of a table, view, materialized view or index; of a schema, routine or trigger only
    RENAME TO / SET SCHEMA (the other actions are not tracked)."""
    def change(object_type, schema, object_name, rename_to=None, signature=None, table_name=None):
        return [ObjectChange(object_type, schema, object_name, Operation.ALTER, statement.start_line,
                             statement.end_line, signature, table_name, rename_to)]

    if cursor.accept_words('materialized', 'view'):
        object_type = ObjectType.MATERIALIZED_VIEW
    else:
        kind = cursor.read_word()
        if kind == 'schema':
            schema_name = cursor.read_identifier()
            if schema_name is None or not cursor.accept_words('rename', 'to'):
                return []
            new_name = cursor.read_identifier()
            if new_name is None:
                return []
            return change(ObjectType.SCHEMA, schema_name, schema_name, ObjectReference(new_name, new_name))
        if kind in ('function', 'procedure'):
            object_type = ObjectType(kind)
            parts = cursor.read_qualified_name()
            if parts is None:
                return []
            argument_list = cursor.read_parenthesized()
            signature = None if argument_list is None else parse_signature(argument_list, object_type)
            schema, object_name = split_qualified_name(parts, default_schema)
            rename_to = parse_rename(cursor, schema, object_name)
            return [] if rename_to is None else change(object_type, schema, object_name, rename_to, signature)
        if kind == 'trigger':
            trigger_name = cursor.read_identifier()
            if trigger_name is None or not cursor.accept_words('on'):
                return []
            table_parts = cursor.read_qualified_name()
            if table_parts is None or not cursor.accept_words('rename', 'to'):
                return []
            new_name = cursor.read_identifier()
            if new_name is None:
                return []
            schema, table_name = split_qualified_name(table_parts, default_schema)
            return change(ObjectType.TRIGGER, schema, trigger_name, ObjectReference(schema, new_name, table_name),
                          table_name=table_name)
        if kind not in ('table', 'view', 'index'):
            return []
        object_type = ObjectType(kind)
    cursor.accept_words('if', 'exists')
    cursor.accept_words('only')
    if cursor.is_words('all', 'in'):
        return []  # ALTER TABLE ALL IN TABLESPACE
    parts = cursor.read_qualified_name()
    if parts is None:
        return []
    schema, object_name = split_qualified_name(parts, default_schema)
    return change(object_type, schema, object_name, parse_rename(cursor, schema, object_name))


def parse_search_path_schema(cursor: TokenCursor) -> Optional[str]:
    """The schema unqualified CREATEs go to after SET [SESSION | LOCAL] search_path TO / = ..."""
    cursor.accept_words('session') or cursor.accept_words('local')
    if not cursor.accept_words('search_path'):
        return None
    if not (cursor.accept_words('to') or cursor.accept_punct('=')):
        return None
    while cursor.peek() is not None:
        token = cursor.peek()
        cursor.position += 1
        if token.kind in ('word', 'quoted', 'string') and token.text != SEARCH_PATH_USER_ENTRY:
            return DEFAULT_SCHEMA if token.kind == 'word' and token.text == 'default' else token.text
    return None


def parse_statement(statement: Statement, default_schema: str) -> Tuple[List[ObjectChange], str]:
    """Object changes made by one statement, and the default schema for the statements after it."""
    cursor = TokenCursor(statement.tokens)
    if cursor.accept_words('create'):
        return parse_create(cursor, statement, default_schema), default_schema
    if cursor.accept_words('drop'):
        return parse_drop(cursor, statement, default_schema), default_schema
    if cursor.accept_words('alter'):
        return parse_alter(cursor, statement, default_schema), default_schema
    if cursor.accept_words('set'):
        return [], parse_search_path_schema(cursor) or default_schema
    return [], default_schema


def parse_do_block(statement: Statement, default_schema: str, warnings: List[Tuple[int, str]]) -> List[ObjectChange]:
    """Changes made by a DO block: it runs during the migration, unlike a function body. Finds DDL
    that starts a PL/pgSQL statement (first, or after begin / then / else / loop); DDL built as a
    string for EXECUTE can't be known without running it. Directives inside the block apply too."""
    body = next((token for token in statement.tokens if token.kind == 'body'), None)
    if body is None:
        return []
    changes = []
    orphan_directives = []
    for inner_statement in split_sql_statements(body.text, body.line, orphan_directives=orphan_directives):
        ignored, links = parse_directives(inner_statement, default_schema, warnings)
        if ignored:
            continue
        inner_changes = []
        tokens = inner_statement.tokens
        for index, token in enumerate(tokens):
            if token.kind != 'word' or token.text not in DDL_VERBS:
                continue
            previous = tokens[index - 1] if index else None
            if previous is None or (previous.kind == 'word' and previous.text in PLPGSQL_STATEMENT_STARTERS):
                sub_statement = Statement(tokens[index:], token.line, inner_statement.end_line)
                inner_changes.extend(parse_statement(sub_statement, default_schema)[0])
        changes.extend(attach_links(links, inner_changes, warnings))
    warn_orphan_directives(orphan_directives, warnings)
    return changes


def parse_object_references(text: str, default_schema: str) -> Tuple[List[ObjectReference], Optional[str]]:
    """'schema.name, name(integer, text), schema.table.trigger' -> references, or an error message."""
    statements = split_sql_statements(text)
    cursor = TokenCursor(statements[0].tokens if statements else [])
    references = []
    while True:
        parts = cursor.read_qualified_name()
        if parts is None:
            return references, 'expected an object name' + (' after ","' if references else '')
        argument_list = cursor.read_parenthesized()
        signature = procedure_signature = None
        if argument_list is not None:  # a function or a procedure: which one is known only when it is looked up
            signature = parse_signature(argument_list, ObjectType.FUNCTION)
            procedure_signature = parse_signature(argument_list, ObjectType.PROCEDURE)
        if len(parts) >= 3:
            references.append(ObjectReference(parts[-3], parts[-1], parts[-2], signature, procedure_signature))
        else:
            schema, object_name = split_qualified_name(parts, default_schema)
            references.append(ObjectReference(schema, object_name, None, signature, procedure_signature))
        if not cursor.accept_punct(','):
            break
    if cursor.peek() is not None or len(statements) > 1:
        return references, f'unexpected "{join_tokens(cursor.tokens[cursor.position:])}"'
    return references, None


def parse_directives(statement: Statement, default_schema: str,
                     warnings: List[Tuple[int, str]]) -> Tuple[bool, List[LinkDirective]]:
    """The statement's debee: directives: (ignore it, its link directives). Mistakes become warnings."""
    ignored = False
    links = []
    for line, text in statement.directives:
        name, _, rest = text.partition(' ')
        name = name.lower()
        if name not in DIRECTIVE_NAMES:
            warnings.append((line, f'unknown directive {DIRECTIVE_PREFIX}{name} (use {", ".join(DIRECTIVE_NAMES)})'))
        elif name == IGNORE_DIRECTIVE:
            ignored = True  # anything after it is a reason for the reader
        else:
            targets, error = parse_object_references(rest, default_schema)
            if error:
                warnings.append((line, f'{DIRECTIVE_PREFIX}{name}: {error}'))
            else:
                links.append(LinkDirective(name, targets, line))
    return ignored, links


def attach_links(links: List[LinkDirective], changes: List[ObjectChange],
                 warnings: List[Tuple[int, str]]) -> List[ObjectChange]:
    """Give each link directive to the statement's changes it fits: continues / replaces to a CREATE,
    continued-by / replaced-by to a DROP."""
    for link in links:
        operations = CREATE_OPERATIONS if link.name in (CONTINUES_DIRECTIVE, REPLACES_DIRECTIVE) else (Operation.DROP,)
        fitting = [change for change in changes if change.operation in operations]
        if not fitting:
            expected = 'CREATE' if operations is CREATE_OPERATIONS else 'DROP'
            warnings.append((link.line, f'{DIRECTIVE_PREFIX}{link.name} belongs to a {expected} of a tracked object'))
        for change in fitting:
            change.links.append(link)
    return changes


def parse_version_marker(statement: Statement) -> Optional[VersionMarker]:
    """A start_version_update / stop_version_update call in a SELECT: positional or named arguments
    (_component := 'x' / _component => 'x'); only literal values are understood."""
    tokens = statement.tokens
    if not tokens or tokens[0].kind != 'word' or tokens[0].text != 'select':
        return None
    for index, token in enumerate(tokens):
        if token.kind != 'word' or token.text not in VERSION_FUNCTION_ARGUMENTS:
            continue
        cursor = TokenCursor(tokens)
        cursor.position = index + 1
        argument_list = cursor.read_parenthesized()
        if argument_list is None:
            continue
        parameter_names = VERSION_FUNCTION_ARGUMENTS[token.text]
        values = {}
        for position, argument in enumerate(split_call_arguments(argument_list)):
            name = parameter_names[position] if position < len(parameter_names) else None
            if len(argument) >= 3 and argument[0].kind == 'word' and argument[1].kind == argument[2].kind == 'punct' \
                    and argument[1].text + argument[2].text in (':=', '=>'):
                name = argument[0].text
                argument = argument[3:]
            if name and argument and argument[0].kind in ('string', 'number'):
                values[name] = argument[0].text.replace("''", "'")
        if '_version' not in values:
            return None
        return VersionMarker(token.text, values['_version'], values.get('_component', DEFAULT_COMPONENT),
                             token.line, values.get('_title'))
    return None


def warn_orphan_directives(orphan_directives: List[Tuple[int, str]], warnings: List[Tuple[int, str]]) -> None:
    for line, text in orphan_directives:
        warnings.append((line, f'{DIRECTIVE_PREFIX}{text} has no statement after it'))


def parse_sql_file(content: str) -> ParsedFile:
    """All object changes and version markers in one file. Every file starts with the default
    search_path: debee runs each file in its own psql session."""
    changes = []
    markers = []
    warnings = []
    orphan_directives = []
    default_schema = DEFAULT_SCHEMA
    for statement in split_sql_statements(content, orphan_directives=orphan_directives):
        ignored, links = parse_directives(statement, default_schema, warnings)
        if ignored:
            continue
        if TokenCursor(statement.tokens).is_words('do'):
            statement_changes = parse_do_block(statement, default_schema, warnings)
        else:
            marker = parse_version_marker(statement)
            if marker is not None:
                markers.append(marker)
                statement_changes = []
            else:
                statement_changes, default_schema = parse_statement(statement, default_schema)
        changes.extend(attach_links(links, statement_changes, warnings))
    warn_orphan_directives(orphan_directives, warnings)
    return ParsedFile(changes, markers, warnings)


def decode_sql(content: bytes) -> str:
    try:
        return content.decode('utf-8-sig')
    except UnicodeDecodeError:
        return content.decode('latin-1')


def map_reference_to_record(reference: ObjectReference) -> dict:
    return {'schema': reference.schema, 'object_name': reference.object_name, 'table_name': reference.table_name,
            'signature': None if reference.signature is None else list(reference.signature),
            'procedure_signature': None if reference.procedure_signature is None else list(reference.procedure_signature)}


def map_record_to_reference(record: dict) -> ObjectReference:
    return ObjectReference(record['schema'], record['object_name'], record['table_name'],
                           None if record['signature'] is None else tuple(record['signature']),
                           None if record['procedure_signature'] is None else tuple(record['procedure_signature']))


def map_change_to_record(change: ObjectChange) -> dict:
    return {
        'object_type': change.object_type.value, 'schema': change.schema, 'object_name': change.object_name,
        'operation': change.operation.value, 'start_line': change.start_line, 'end_line': change.end_line,
        'signature': None if change.signature is None else list(change.signature),
        'table_name': change.table_name,
        'rename_to': None if change.rename_to is None else map_reference_to_record(change.rename_to),
        'on_table': change.on_table,
        'links': [{'name': link.name, 'line': link.line,
                   'targets': [map_reference_to_record(target) for target in link.targets]} for link in change.links],
    }


def map_record_to_change(record: dict) -> ObjectChange:
    return ObjectChange(
        ObjectType(record['object_type']), record['schema'], record['object_name'], Operation(record['operation']),
        record['start_line'], record['end_line'],
        None if record['signature'] is None else tuple(record['signature']), record['table_name'],
        None if record['rename_to'] is None else map_record_to_reference(record['rename_to']), record['on_table'],
        [LinkDirective(link['name'], [map_record_to_reference(target) for target in link['targets']], link['line'])
         for link in record['links']])


def map_marker_to_record(marker: VersionMarker) -> dict:
    return {'function_name': marker.function_name, 'version': marker.version, 'component': marker.component,
            'line': marker.line, 'title': marker.title}


def map_record_to_marker(record: dict) -> VersionMarker:
    return VersionMarker(record['function_name'], record['version'], record['component'], record['line'],
                         record['title'])


def strip_version_prefix(version: str) -> str:
    return version[1:] if version[:1] in ('v', 'V') else version


def format_release_label(release: Release, with_component: bool = True) -> str:
    """v9, or v1.1:keen_auth_permissions for a component other than main — the form --from / --to read."""
    label = 'v' + strip_version_prefix(release.version)
    if with_component and release.component != DEFAULT_COMPONENT:
        label += ':' + release.component
    return label


def format_revision_reference(revision: ObjectRevision) -> str:
    """file:line:OPERATION — the format the HTML dashboard parses."""
    return f'{revision.sql_file.file_name}:{revision.change.start_line}:{revision.change.operation.value}'


def format_revision_title(db_object: DbObject, revision: ObjectRevision) -> str:
    change = revision.change
    release = f' ({format_release_label(revision.release)})' if revision.release else ''
    return (f'{db_object.display_name} r{revision.number}{release} - '
            f'{revision.sql_file.file_name}:{change.start_line}-{change.end_line}')


def make_safe_file_name(text: str) -> str:
    return FILE_NAME_UNSAFE_PATTERN.sub('_', text)


def escape_markdown(text: str) -> str:
    return text.replace('_', '\\_')


# --- Providers -------------------------------------------------------------


def get_sql_files(adhoc_directory: Optional[str]) -> List[SqlFile]:
    """Migration files of the current folder in run order, then the ad-hoc scripts by path."""
    ordered = []
    for path in Path('.').iterdir():
        if not path.is_file() or path.suffix.lower() != '.sql':  # *.SQL too, as the orchestrators run them
            continue
        name = path.name
        migration_match = MIGRATION_FILE_PATTERN.match(name)
        post_update_match = POST_UPDATE_FILE_PATTERN.match(name)
        if migration_match:
            number = int(migration_match.group(1))
            ordered.append(((0, number, name), SqlFile(path, name, Source.MIGRATION, number)))
        elif post_update_match:
            ordered.append(((1, int(post_update_match.group(1)), name), SqlFile(path, name, Source.MIGRATION)))
        elif name.lower() == EXAMPLES_FILE_NAME:
            ordered.append(((2, 0, name), SqlFile(path, name, Source.MIGRATION)))

    if adhoc_directory and Path(adhoc_directory).is_dir():
        for path in Path(adhoc_directory).glob('**/*.sql'):
            if path.is_file():
                try:
                    file_name = path.resolve().relative_to(Path.cwd().resolve()).as_posix()
                except ValueError:
                    file_name = path.as_posix()
                ordered.append(((3, 0, file_name), SqlFile(path, file_name, Source.ADHOC)))

    return [sql_file for _, sql_file in sorted(ordered, key=lambda item: item[0])]


def read_file_bytes(path: Path) -> bytes:
    try:
        return path.read_bytes()
    except OSError as error:
        raise ExtractError(f'Cannot read {path}: {error}')


def read_file_lines(path: Path) -> List[str]:
    return decode_sql(read_file_bytes(path)).splitlines()


def read_cache() -> dict:
    cache_path = CACHE_DIRECTORY / CACHE_FILE_NAME
    try:
        cache = json.loads(cache_path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return {}
    return cache if cache.get('parser_version') == PARSER_VERSION else {}


def save_cache(cache: dict) -> None:
    try:
        CACHE_DIRECTORY.mkdir(exist_ok=True)
        gitignore_path = CACHE_DIRECTORY / '.gitignore'
        if not gitignore_path.exists():
            gitignore_path.write_text('*\n', encoding='utf-8')  # the cache folder ignores itself
        (CACHE_DIRECTORY / CACHE_FILE_NAME).write_text(json.dumps(cache), encoding='utf-8')
    except OSError as error:
        print(f'Warning: cache not saved: {error}', file=sys.stderr)


def read_setting(name: str) -> Optional[str]:
    """A variable from the environment, else from .debee.env / debee.env in the current folder."""
    if os.environ.get(name):
        return os.environ[name]
    for env_file_name in ENV_FILE_NAMES:
        try:
            lines = Path(env_file_name).read_text(encoding='utf-8-sig').splitlines()
        except OSError:
            continue
        for line in lines:
            key, separator, value = line.partition('=')
            if separator and key.strip() == name and value.strip():
                return value.split(' #')[0].strip()
    return None


def read_template() -> Optional[str]:
    try:
        return TEMPLATE_PATH.read_text(encoding='utf-8')
    except OSError:
        return None


def save_text(path: str, text: str) -> None:
    with open(path, 'w', encoding='utf-8', newline='') as output_file:
        output_file.write(text)


def get_diff_directory() -> Path:
    """A new folder for one comparison; folders older than a day are removed."""
    root = Path(tempfile.gettempdir()) / DIFF_TEMP_DIRECTORY_NAME
    root.mkdir(exist_ok=True)
    for old_directory in root.iterdir():
        try:
            if time.time() - old_directory.stat().st_mtime > DIFF_TEMP_MAX_AGE_SECONDS:
                shutil.rmtree(old_directory, ignore_errors=True)
        except OSError:
            pass
    return Path(tempfile.mkdtemp(dir=root))


def run_diff_tool(command_template: str, placeholders: Dict[str, str]) -> None:
    """Start the diff tool and return without waiting (GUI tools stay open)."""
    arguments = shlex.split(command_template, posix=os.name != 'nt')
    arguments = [argument[1:-1] if len(argument) > 1 and argument[0] == argument[-1] == '"' else argument
                 for argument in arguments]
    if not any('{left}' in argument for argument in arguments):
        arguments += ['{left}', '{right}']
    try:
        arguments = [argument.format(**placeholders) for argument in arguments]
    except (KeyError, IndexError, ValueError) as error:
        raise ExtractError(f'{DIFF_TOOL_VARIABLE} may only use {{left}} {{right}} {{left_title}} {{right_title}}: {error}')
    executable = shutil.which(arguments[0]) or arguments[0]  # finds code.cmd and friends on Windows
    try:
        subprocess.Popen([executable] + arguments[1:])
    except OSError as error:
        raise ExtractError(f'Cannot start {DIFF_TOOL_VARIABLE} "{arguments[0]}": {error}')


# --- Management ------------------------------------------------------------


def parse_sql_files(sql_files: List[SqlFile], use_cache: bool) -> Dict[str, ParsedFile]:
    """Changes and version markers per file; files whose content hash is in the cache are not parsed again."""
    cache = read_cache() if use_cache else {}
    cached_files = cache.get('files', {})
    new_cache_files = {}
    parsed_files = {}
    parsed_count = 0
    for sql_file in sql_files:
        content = read_file_bytes(sql_file.path)
        content_hash = hashlib.sha256(content).hexdigest()
        cached = cached_files.get(sql_file.file_name)
        if cached and cached.get('sha256') == content_hash:
            parsed_file = ParsedFile([map_record_to_change(record) for record in cached['changes']],
                                     [map_record_to_marker(record) for record in cached['markers']],
                                     [tuple(warning) for warning in cached['warnings']])
        else:
            parsed_file = parse_sql_file(decode_sql(content))
            parsed_count += 1
        parsed_files[sql_file.file_name] = parsed_file
        new_cache_files[sql_file.file_name] = {
            'sha256': content_hash,
            'changes': [map_change_to_record(change) for change in parsed_file.changes],
            'markers': [map_marker_to_record(marker) for marker in parsed_file.markers],
            'warnings': parsed_file.warnings,
        }
    print(f'Scanned {len(sql_files)} SQL files ({parsed_count} parsed, {len(sql_files) - parsed_count} from cache)',
          file=sys.stderr)
    if use_cache and (parsed_count or set(cached_files) != set(new_cache_files)):
        save_cache({'parser_version': PARSER_VERSION, 'files': new_cache_files})
    return parsed_files


def get_or_create_object(objects: Dict[tuple, DbObject], object_type: ObjectType, schema: str, object_name: str,
                         table_name: Optional[str]) -> DbObject:
    key = (schema, object_name, object_type.value, table_name or '')
    db_object = objects.get(key)
    if db_object is None:
        db_object = objects[key] = DbObject(object_type, schema, object_name, table_name)
    return db_object


def add_revision(objects: Dict[tuple, DbObject], revision: ObjectRevision) -> DbObject:
    """Append a revision to its object. A routine's last revision is the newest definition of an
    overload that still exists: dropping one overload doesn't hide the others."""
    change = revision.change
    db_object = get_or_create_object(objects, change.object_type, change.schema, change.object_name, change.table_name)
    revision.number = len(db_object.revisions) + 1
    db_object.revisions.append(revision)
    db_object.last_revision = revision
    if change.operation in CREATE_OPERATIONS:
        db_object.moved = False

    if change.object_type in ROUTINE_TYPES:
        live_overloads = db_object.live_overloads
        if change.operation is not Operation.DROP:
            live_overloads.pop(change.signature, None)
            live_overloads[change.signature] = revision
        elif change.signature is None:
            live_overloads.clear()
        else:
            live_overloads.pop(change.signature, None)
            if live_overloads:
                db_object.last_revision = list(live_overloads.values())[-1]
    return db_object


def get_latest_signature(db_object: DbObject) -> Optional[Tuple[str, ...]]:
    """The overload a link or rename without an argument list means: the only live one, else the
    newest one with an argument list."""
    live_signatures = [signature for signature in db_object.live_overloads if signature is not None]
    if len(live_signatures) == 1:
        return live_signatures[0]
    for revision in reversed(db_object.revisions):
        if revision.change.signature is not None:
            return revision.change.signature
    return None


def get_object_identity(db_object: DbObject, signature: Optional[Tuple[str, ...]] = None) -> Identity:
    if db_object.object_type not in ROUTINE_TYPES:
        signature = None
    return db_object.object_type.value, db_object.schema, db_object.object_name, db_object.table_name or '', signature


def walk_lineage(db_object: DbObject, identity: Identity, start_index: int):
    """The revisions of one line of an object, newest first, from start_index back: those of
    `identity`, and before a rename or continuation those of the identity it came from."""
    start_position = db_object.revisions[start_index].position
    transitions = sorted((transition for transition in db_object.transitions if transition.position <= start_position),
                         key=lambda transition: transition.position, reverse=True)
    transition_index = 0
    for index in range(start_index, -1, -1):
        revision = db_object.revisions[index]
        while transition_index < len(transitions) and revision.position <= transitions[transition_index].position:
            transition = transitions[transition_index]
            if identity_matches(transition.to_identity, identity):
                identity = transition.from_identity
            transition_index += 1
        if identity_matches(get_change_identity(revision.change), identity):
            yield revision


def find_copy(db_object: DbObject, revision: ObjectRevision) -> ObjectRevision:
    origin = revision.origin or revision
    return next(candidate for candidate in db_object.revisions if (candidate.origin or candidate) is origin)


def renumber_revisions(db_object: DbObject) -> None:
    db_object.revisions.sort(key=lambda revision: revision.position)
    for number, revision in enumerate(db_object.revisions, 1):
        revision.number = number


def continue_object(source: DbObject, source_identity: Identity, target: DbObject, target_identity: Identity,
                    revision: ObjectRevision, cause: Optional[str]) -> None:
    """target carries on source's line: it gets copies of the line's revisions up to `revision` (the
    rename, or the statement with the directive), so its history and points reach back across the
    change of name or signature."""
    cut = max((index for index, candidate in enumerate(source.revisions) if candidate.position <= revision.position),
              default=None)
    line = [] if cut is None else list(walk_lineage(source, source_identity, cut))
    known = {candidate.origin or candidate for candidate in target.revisions}
    for candidate in reversed(line):
        origin = candidate.origin or candidate
        if origin not in known:
            known.add(origin)
            target.revisions.append(ObjectRevision(0, candidate.sql_file, candidate.change, candidate.position,
                                                   candidate.release, origin))
    for transition in source.transitions:
        if transition.position <= revision.position and transition not in target.transitions:
            target.transitions.append(transition)
    if source_identity != target_identity:
        target.transitions.append(Transition(line[0].position if line else revision.position,
                                             source_identity, target_identity))
    renumber_revisions(target)
    link = ObjectLink(CONTINUES_DIRECTIVE, source, target, revision, source_identity[4], cause)
    if source is not target:  # a new overload continuing an old one is listed once
        source.successors.append(link)
    target.predecessors.append(link)


def move_object(objects: Dict[tuple, DbObject], source: DbObject, new_schema: str, new_name: str,
                new_table: Optional[str], revision: ObjectRevision, cause: str,
                signatures: Optional[List[Optional[Tuple[str, ...]]]] = None) -> DbObject:
    """A rename: the live object (for a routine: the given overloads, default all live ones) continues
    under the new name, the old name holds nothing until it is created again."""
    target = get_or_create_object(objects, source.object_type, new_schema, new_name, new_table)
    if source.object_type in ROUTINE_TYPES:
        for signature in signatures if signatures is not None else list(source.live_overloads):
            continue_object(source, get_object_identity(source, signature), target,
                            get_object_identity(target, signature), revision, cause)
            live_revision = source.live_overloads.pop(signature, None)
            if live_revision is not None:
                target.live_overloads.pop(signature, None)
                target.live_overloads[signature] = find_copy(target, live_revision)
        if target.live_overloads:
            target.last_revision = list(target.live_overloads.values())[-1]
        elif target.last_revision is None and target.revisions:
            target.last_revision = target.revisions[-1]
        if source.live_overloads:
            source.last_revision = list(source.live_overloads.values())[-1]
        else:
            source.moved = True
    else:
        continue_object(source, get_object_identity(source), target, get_object_identity(target), revision, cause)
        target.last_revision = find_copy(target, source.last_revision)
        source.moved = True
    target.moved = False
    return target


def link_replacement(source: DbObject, target: DbObject, revision: ObjectRevision) -> None:
    """target took over from source: linked, the histories stay apart."""
    if any(link.target is target and link.kind == REPLACES_DIRECTIVE for link in source.successors):
        return
    link = ObjectLink(REPLACES_DIRECTIVE, source, target, revision)
    source.successors.append(link)
    target.predecessors.append(link)


def get_reference_signature(reference: ObjectReference, object_type: ObjectType) -> Optional[Tuple[str, ...]]:
    """The arguments a reference gives, as they identify an object of this type: OUT arguments count
    for a procedure, not for a function."""
    return reference.procedure_signature if object_type is ObjectType.PROCEDURE else reference.signature


def find_link_object(objects: Dict[tuple, DbObject], reference: ObjectReference,
                     preferred_type: ObjectType) -> Optional[DbObject]:
    """The object a directive names: the same type as the statement's object when there are several."""
    candidates = [db_object for db_object in objects.values()
                  if (db_object.schema, db_object.object_name, db_object.table_name or '')
                  == (reference.schema, reference.object_name, reference.table_name or '')
                  and (reference.signature is None
                       or any(revision.change.signature == get_reference_signature(reference, db_object.object_type)
                              for revision in db_object.revisions))]
    preferred = [db_object for db_object in candidates if db_object.object_type is preferred_type]
    if preferred:
        return preferred[0]
    return candidates[0] if len(candidates) == 1 else None


def reference_matches(reference: ObjectReference, change: ObjectChange) -> bool:
    return ((reference.schema, reference.object_name, reference.table_name or '')
            == (change.schema, change.object_name, change.table_name or '')
            and (reference.signature is None
                 or get_reference_signature(reference, change.object_type) == change.signature))


def format_reference(reference: ObjectReference) -> str:
    """As written: with every argument, OUT ones too"""
    name = format_object_name(ObjectType.TABLE, reference.schema, reference.object_name, reference.table_name)
    return name if reference.signature is None else f'{name}({", ".join(reference.procedure_signature)})'


class IndexBuilder:
    """Builds the objects in run order: revisions, versions, renames and directive links."""

    def __init__(self):
        self.objects = {}
        self.warnings = []
        self.pending_links = []
        self.index_tables = {}  # (schema, index name) -> table name

    def warn(self, sql_file: SqlFile, line: int, message: str) -> None:
        self.warnings.append(f'{sql_file.file_name}:{line}: {message}')

    def add_change(self, sql_file: SqlFile, change: ObjectChange, position: Position, release: Optional[Release]) -> None:
        if change.rename_to is not None and change.object_type in ROUTINE_TYPES and change.signature is None:
            existing = self.objects.get((change.schema, change.object_name, change.object_type.value, ''))
            if existing is not None:
                change.signature = get_latest_signature(existing)  # ALTER FUNCTION f RENAME TO g: its only overload
        revision = ObjectRevision(0, sql_file, change, position, release)
        db_object = add_revision(self.objects, revision)

        if change.object_type is ObjectType.INDEX:
            if change.operation in CREATE_OPERATIONS and change.on_table:
                self.index_tables[(change.schema, change.object_name)] = change.on_table
            elif change.operation is Operation.DROP:
                self.index_tables.pop((change.schema, change.object_name), None)
        if change.rename_to is not None:
            self.rename(db_object, revision)
        if change.operation in CREATE_OPERATIONS:
            self.resolve_pending_links(db_object, change)
        for link in change.links:
            for reference in link.targets:
                self.apply_link(link, reference, db_object, revision)

    def rename(self, db_object: DbObject, revision: ObjectRevision) -> None:
        change = revision.change
        new_name = change.rename_to
        if db_object.object_type is ObjectType.SCHEMA:
            old_schema = db_object.schema
            move_object(self.objects, db_object, new_name.object_name, new_name.object_name, None, revision, 'rename')
            for other in list(self.objects.values()):
                if other.schema == old_schema and other.object_type is not ObjectType.SCHEMA and other.is_live:
                    move_object(self.objects, other, new_name.object_name, other.object_name, other.table_name,
                                revision, 'schema rename')
            self.index_tables = {(new_name.object_name if schema == old_schema else schema, index_name): table
                                 for (schema, index_name), table in self.index_tables.items()}
            return

        signatures = [change.signature] if db_object.object_type in ROUTINE_TYPES else None
        move_object(self.objects, db_object, new_name.schema, new_name.object_name, new_name.table_name,
                    revision, 'rename', signatures)
        if db_object.object_type in RELATION_TYPES:
            self.move_dependents(db_object.schema, db_object.object_name, new_name.schema, new_name.object_name, revision)

    def move_dependents(self, old_schema: str, old_table: str, new_schema: str, new_table: str,
                        revision: ObjectRevision) -> None:
        """Triggers follow their table; indexes follow it to another schema."""
        for other in list(self.objects.values()):
            if other.object_type is ObjectType.TRIGGER and other.schema == old_schema \
                    and other.table_name == old_table and other.is_live:
                move_object(self.objects, other, new_schema, other.object_name, new_table, revision, 'table rename')
        for (schema, index_name), table in list(self.index_tables.items()):
            if (schema, table) != (old_schema, old_table):
                continue
            del self.index_tables[(schema, index_name)]
            self.index_tables[(new_schema, index_name)] = new_table
            index_object = self.objects.get((schema, index_name, ObjectType.INDEX.value, ''))
            if new_schema != old_schema and index_object is not None and index_object.is_live:
                move_object(self.objects, index_object, new_schema, index_name, None, revision, 'table rename')

    def apply_link(self, link: LinkDirective, reference: ObjectReference, db_object: DbObject,
                   revision: ObjectRevision) -> None:
        change = revision.change
        if link.name in (CONTINUES_DIRECTIVE, REPLACES_DIRECTIVE):  # on a CREATE: the reference came before
            source = find_link_object(self.objects, reference, change.object_type)
            if source is None or not any(candidate.position < revision.position for candidate in source.revisions):
                self.warn(revision.sql_file, link.line, f'{DIRECTIVE_PREFIX}{link.name} {format_reference(reference)}: '
                          'no such object before this statement')
            elif link.name == REPLACES_DIRECTIVE:
                link_replacement(source, db_object, revision)
            else:
                self.continue_line(source, get_reference_signature(reference, source.object_type), db_object,
                                   get_change_identity(change), revision)
            return
        # on a DROP: the reference exists already or is created later
        target = find_link_object(self.objects, reference, change.object_type)
        pending = PendingLink(link.name, db_object, change.signature, reference, revision)
        if target is not None and target is not db_object and target.is_live:
            self.complete_link(pending, target, target.last_revision.change)
        else:
            self.pending_links.append(pending)

    def continue_line(self, source: DbObject, source_signature: Optional[Tuple[str, ...]], target: DbObject,
                      target_identity: Identity, revision: ObjectRevision) -> None:
        if source.object_type in ROUTINE_TYPES and source_signature is None:
            source_signature = get_latest_signature(source)
        continue_object(source, get_object_identity(source, source_signature), target, target_identity, revision, None)

    def complete_link(self, pending: PendingLink, target: DbObject, target_change: ObjectChange) -> None:
        if pending.name == REPLACED_BY_DIRECTIVE:
            link_replacement(pending.source, target, pending.revision)
        else:
            target_identity = get_object_identity(
                target, get_reference_signature(pending.reference, target.object_type) or target_change.signature)
            self.continue_line(pending.source, pending.source_signature, target, target_identity, pending.revision)

    def resolve_pending_links(self, db_object: DbObject, change: ObjectChange) -> None:
        for pending in list(self.pending_links):
            if pending.source is not db_object and reference_matches(pending.reference, change):
                self.pending_links.remove(pending)
                self.complete_link(pending, db_object, change)

    def finish(self) -> None:
        for pending in self.pending_links:
            self.warn(pending.revision.sql_file, pending.revision.change.start_line,
                      f'{DIRECTIVE_PREFIX}{pending.name} {format_reference(pending.reference)}: '
                      'never created after this statement')


def build_index(sql_files: List[SqlFile], parsed_files: Dict[str, ParsedFile]) -> ProjectIndex:
    """Every object with its revisions in run order, and the versions they belong to. A version runs
    from its start to its stop, or to the next start of its component when the stop is missing;
    only numbered migrations carry versions (post-update and ad-hoc scripts run outside them)."""
    builder = IndexBuilder()
    releases = []
    open_releases = {}  # component -> Release; the last one started is the innermost
    last_migration_index = -1
    for file_index, sql_file in enumerate(sql_files):
        parsed_file = parsed_files[sql_file.file_name]
        for line, message in parsed_file.warnings:
            builder.warn(sql_file, line, message)
        carries_versions = sql_file.migration_number is not None
        if carries_versions:
            last_migration_index = file_index
        events = [(change.start_line, 1, change) for change in parsed_file.changes]
        if carries_versions:
            events += [(marker.line, 0, marker) for marker in parsed_file.markers]
        for line, _, event in sorted(events, key=lambda item: item[:2]):
            position = (file_index, line)
            if isinstance(event, VersionMarker):
                previous = open_releases.pop(event.component, None)
                if previous is not None:
                    previous.end_position = position
                    previous.end_file = sql_file
                    previous.end_line = line
                    previous.stopped = event.function_name == STOP_VERSION_FUNCTION
                if event.function_name == START_VERSION_FUNCTION:
                    release = Release(event.component, event.version, event.title, sql_file, line, position)
                    releases.append(release)
                    open_releases[event.component] = release
                continue
            release = list(open_releases.values())[-1] if carries_versions and open_releases else None
            builder.add_change(sql_file, event, position, release)
    for release in open_releases.values():
        release.end_position = (last_migration_index, sys.maxsize)  # never ended: up to the last migration
    builder.finish()
    return ProjectIndex(sql_files, builder.objects, releases, builder.warnings)


def extract_index(use_cache: bool) -> ProjectIndex:
    sql_files = get_sql_files(read_setting(ADHOC_DIRECTORY_VARIABLE))
    return build_index(sql_files, parse_sql_files(sql_files, use_cache))


def print_warnings(index: ProjectIndex, in_full: bool) -> None:
    if in_full:
        for warning in index.warnings:
            print(f'Warning: {warning}', file=sys.stderr)
    elif index.warnings:
        print(f'{format_count(len(index.warnings), "warning")} about renames and directives '
              '(the report lists them)', file=sys.stderr)


def find_object(objects: Dict[tuple, DbObject], reference: str, object_type: Optional[str]) -> DbObject:
    """Resolve 'schema.name', 'name' or (triggers) 'schema.table.trigger' to one object."""
    parts = reference.split('.')
    candidates = []
    for db_object in objects.values():
        if object_type and db_object.object_type.value != object_type:
            continue
        if len(parts) == 1:
            matches = db_object.object_name == parts[0]
        elif len(parts) == 2:
            matches = (db_object.schema, db_object.object_name) == (parts[0], parts[1])
        else:
            matches = (db_object.schema, db_object.table_name, db_object.object_name) == tuple(parts[-3:])
        if matches:
            candidates.append(db_object)
    if not candidates:
        lowered = [part.lower() for part in parts]
        if lowered != parts:
            return find_object(objects, '.'.join(lowered), object_type)
        raise ExtractError(f'No object named {reference}' + (f' of type {object_type}' if object_type else ''))
    if len(candidates) > 1:
        listed = ', '.join(f'{candidate.display_name} ({candidate.object_type.value})' for candidate in candidates)
        raise ExtractError(f'{reference} is ambiguous: {listed}. Qualify the name or use --type.')
    return candidates[0]


def is_release_point(point: str) -> bool:
    return point[:1] in ('v', 'V')


def parse_migration_point(point: str) -> int:
    if not point[1:].isdigit():
        raise ExtractError(f'Invalid point {point}: use N, -N, @NNN or vX')
    return int(point[1:])


def find_release(releases: List[Release], point: str) -> Release:
    """The version named by vX or vX:component. Without a component, X must belong to one component."""
    version, _, component = point[1:].partition(':')
    candidates = [release for release in releases
                  if strip_version_prefix(release.version) == strip_version_prefix(version)
                  and (not component or release.component == component)]
    if not candidates:
        if not releases:
            raise ExtractError(f'No version {point}: the migrations have no {START_VERSION_FUNCTION} calls')
        raise ExtractError(f'No version {point}' + (f' of component {component}' if component else '')
                           + '. Run --versions to see them.')
    components = sorted({release.component for release in candidates})
    if len(components) > 1:
        labels = ', '.join(f'v{strip_version_prefix(version)}:{name}' for name in components)
        raise ExtractError(f'{point} is ambiguous: {labels}')
    return candidates[-1]


def find_revision_as_of(db_object: DbObject, label: str, is_included) -> ObjectRevision:
    """The last revision a point includes, following the line of the definition in effect: another
    overload of a routine, or the object a renamed one replaced under the same name, doesn't count
    unless the line has nothing at that point."""
    candidates = [revision for revision in db_object.revisions if is_included(revision)]
    if not candidates:
        replaced = [link.source.display_name for link in db_object.predecessors if link.kind == REPLACES_DIRECTIVE]
        hint = f' (it replaces {", ".join(replaced)})' if replaced else ''
        raise ExtractError(f'{db_object.display_name} does not exist yet as of {label}{hint}')
    current = db_object.last_revision
    identity = get_change_identity(current.change)
    in_line = next((revision for revision in walk_lineage(db_object, identity, current.number - 1)
                    if is_included(revision)), None)
    if in_line is not None:
        return in_line
    fallback = candidates[-1]
    print(f'Note: {format_identity(identity)} has no revision as of {label}; '
          f'using r{fallback.number} of {format_identity(get_change_identity(fallback.change))}', file=sys.stderr)
    return fallback


def resolve_revision(db_object: DbObject, point: str, releases: List[Release]) -> ObjectRevision:
    """A revision from N (1-based), -N (from the end), @NNN (the last revision as of migration NNN)
    or vX[:component] (the last revision as of the end of version X)."""
    revisions = db_object.revisions
    if point.startswith('@'):
        migration_number = parse_migration_point(point)
        return find_revision_as_of(
            db_object, f'migration {point[1:]}',
            lambda revision: revision.sql_file.migration_number is not None
            and revision.sql_file.migration_number <= migration_number)
    if is_release_point(point):
        release = find_release(releases, point)
        return find_revision_as_of(db_object, format_release_label(release),
                                   lambda revision: revision.position <= release.end_position)
    try:
        number = int(point)
    except ValueError:
        raise ExtractError(f'Invalid point {point}: use N, -N, @NNN or vX')
    index = number - 1 if number > 0 else len(revisions) + number
    if number == 0 or not 0 <= index < len(revisions):
        raise ExtractError(f'{db_object.display_name} has revisions 1..{len(revisions)}, not {point}')
    return revisions[index]


def get_previous_revision(db_object: DbObject, revision: ObjectRevision) -> ObjectRevision:
    """The revision before this one in its line: for a routine the same overload, across renames the
    old name, so a change to another overload doesn't hide the one that matters. A DROP before a
    re-create is skipped: the definitions are compared."""
    identity = get_change_identity(revision.change)
    previous = next((candidate for candidate in walk_lineage(db_object, identity, revision.number - 1)
                     if candidate is not revision and candidate.change.operation is not Operation.DROP), None)
    if previous is None:
        raise ExtractError(f'r{revision.number} is the first revision of {format_identity(identity)}; nothing before it'
                           ' (use --from and --to to compare with another one)')
    return previous


def get_default_diff_revisions(db_object: DbObject) -> Tuple[ObjectRevision, ObjectRevision]:
    """(from, to): the revision before the definition in effect, and that definition."""
    if len(db_object.revisions) < 2:
        raise ExtractError(f'{db_object.display_name} has only one revision; nothing to compare')
    current = db_object.last_revision
    return get_previous_revision(db_object, current), current


def build_revision_text(db_object: DbObject, revision: ObjectRevision) -> str:
    """The SQL of a revision, cut from its file. An ALTER is shown with the statements it builds on
    (back to the last CREATE, across renames), so a table's revision reads as its definition at that point."""
    part_revisions = [revision]
    if revision.change.operation is Operation.ALTER:
        for earlier in walk_lineage(db_object, get_change_identity(revision.change), revision.number - 1):
            if earlier is revision:
                continue
            part_revisions.append(earlier)
            if earlier.change.operation is not Operation.ALTER:
                break
    parts = []
    lines_by_path = {}
    for part_revision in reversed(part_revisions):
        path = part_revision.sql_file.path
        if path not in lines_by_path:
            lines_by_path[path] = read_file_lines(path)
        change = part_revision.change
        header = (f'-- r{part_revision.number} {part_revision.sql_file.file_name}:{change.start_line}-{change.end_line} '
                  f'{change.operation.value}')
        if part_revision.release:
            header += f' ({format_release_label(part_revision.release)})'
        parts.append(header + '\n' + '\n'.join(lines_by_path[path][change.start_line - 1:change.end_line]))
    return '\n\n'.join(parts) + '\n'


# --- I/O -------------------------------------------------------------------


def split_revisions_by_source(db_object: DbObject) -> Tuple[List[ObjectRevision], List[ObjectRevision]]:
    migration_revisions = [revision for revision in db_object.revisions if revision.sql_file.source is Source.MIGRATION]
    adhoc_revisions = [revision for revision in db_object.revisions if revision.sql_file.source is Source.ADHOC]
    return migration_revisions, adhoc_revisions


def get_sorted_objects(objects: Dict[tuple, DbObject]) -> List[DbObject]:
    return [objects[key] for key in sorted(objects)]


def map_object_to_json(db_object: DbObject) -> dict:
    last_change = db_object.last_revision.change
    record = {
        'schema': db_object.schema,
        'object_name': db_object.object_name,
        'object_type': db_object.object_type.value,
    }
    if db_object.table_name:
        record['table_name'] = db_object.table_name
    record.update({
        'last_update_file': db_object.last_revision.sql_file.file_name,
        'last_update_line': last_change.start_line,
        'last_update_end_line': last_change.end_line,
        'last_update_operation': last_change.operation.value,
        'last_update_source': db_object.last_revision.sql_file.source.value,
        'total_updates': len(db_object.revisions),
        'all_updates': [],
    })
    for revision in db_object.revisions:
        update = {
            'file': revision.sql_file.file_name,
            'line': revision.change.start_line,
            'end_line': revision.change.end_line,
            'operation': revision.change.operation.value,
            'source': revision.sql_file.source.value,
        }
        if db_object.object_type in ROUTINE_TYPES:
            update['signature'] = format_signature(revision.change.signature)
        update['version'] = revision.release.version if revision.release else None
        update['component'] = revision.release.component if revision.release else None
        name = get_revision_name(db_object, revision)
        if name:
            update['name'] = name
        if revision.change.rename_to is not None:
            update['renamed_to'] = format_identity(get_renamed_identity(revision.change))
        record['all_updates'].append(update)
    for key, links, is_predecessor in (('continues', get_links(db_object.predecessors, CONTINUES_DIRECTIVE), True),
                                       ('replaces', get_links(db_object.predecessors, REPLACES_DIRECTIVE), True),
                                       ('continued_by', get_links(db_object.successors, CONTINUES_DIRECTIVE), False),
                                       ('replaced_by', get_links(db_object.successors, REPLACES_DIRECTIVE), False)):
        if links:
            record[key] = [map_link_to_json(link, is_predecessor) for link in links]
    return record


def get_links(links: List[ObjectLink], kind: str) -> List[ObjectLink]:
    return [link for link in links if link.kind == kind]


def format_link_object(link: ObjectLink, is_predecessor: bool) -> str:
    if not is_predecessor:
        return link.target.display_name
    if link.kind == CONTINUES_DIRECTIVE:
        return format_identity(get_object_identity(link.source, link.source_signature))
    return link.source.display_name


def map_link_to_json(link: ObjectLink, is_predecessor: bool) -> dict:
    revision = link.revision
    return {'object': format_link_object(link, is_predecessor), 'cause': link.cause or 'directive',
            'file': revision.sql_file.file_name, 'line': revision.change.start_line,
            'version': revision.release.version if revision.release else None}


def get_revision_name(db_object: DbObject, revision: ObjectRevision) -> Optional[str]:
    """The name a revision was made under, when it isn't the object's own (before a rename)."""
    change = revision.change
    if (change.object_type, change.schema, change.object_name, change.table_name or '') == \
            (db_object.object_type, db_object.schema, db_object.object_name, db_object.table_name or ''):
        return None
    return format_object_name(change.object_type, change.schema, change.object_name, change.table_name)


def generate_json(objects: Dict[tuple, DbObject]) -> str:
    return json.dumps([map_object_to_json(db_object) for db_object in get_sorted_objects(objects)], indent=2)


def generate_csv(objects: Dict[tuple, DbObject]) -> str:
    output = io.StringIO()
    writer = csv.writer(output, lineterminator='\n')
    writer.writerow(['Schema', 'ObjectName', 'ObjectType', 'LastUpdateFile', 'LastUpdateLine', 'TotalUpdates',
                     'LastUpdateSource', 'AllUpdates'])
    for db_object in get_sorted_objects(objects):
        all_updates = '; '.join(f'{format_revision_reference(revision)}({revision.sql_file.source.value})'
                                for revision in db_object.revisions)
        last_source = 'Ad-hoc' if db_object.last_revision.sql_file.source is Source.ADHOC else 'Migration'
        writer.writerow([db_object.schema, db_object.object_name, db_object.object_type.value,
                         db_object.last_revision.sql_file.file_name, db_object.last_revision.change.start_line,
                         len(db_object.revisions), last_source, all_updates])
    return output.getvalue()


def generate_markdown(objects: Dict[tuple, DbObject]) -> str:
    lines = [
        '# Database Objects Tracking\n',
        '| Schema | Object Name | Type | Last File | Line | Updates | Migration Updates | Ad-hoc Updates |',
        '|--------|-------------|------|-----------|------|---------|------------------|----------------|',
    ]
    for db_object in get_sorted_objects(objects):
        migration_revisions, adhoc_revisions = split_revisions_by_source(db_object)
        migration_text = '<br>'.join(escape_markdown(f'{v.sql_file.file_name}:{v.change.start_line}')
                                     for v in migration_revisions) or '-'
        adhoc_text = '<br>'.join(escape_markdown(f'{v.sql_file.file_name}:{v.change.start_line}')
                                 for v in adhoc_revisions) or '-'
        lines.append(
            f'| {escape_markdown(db_object.schema)} | {escape_markdown(db_object.object_name)} | '
            f'{db_object.object_type.value} | {escape_markdown(db_object.last_revision.sql_file.file_name)} | '
            f'{db_object.last_revision.change.start_line} | {len(db_object.revisions)} | {migration_text} | {adhoc_text} |')

    count_by_type = {}
    count_by_schema = {}
    adhoc_update_count = 0
    for db_object in objects.values():
        count_by_type[db_object.object_type.value] = count_by_type.get(db_object.object_type.value, 0) + 1
        count_by_schema[db_object.schema] = count_by_schema.get(db_object.schema, 0) + 1
        adhoc_update_count += sum(1 for revision in split_revisions_by_source(db_object)[1] if revision.origin is None)
    update_count = sum(1 for db_object in objects.values() for revision in db_object.revisions if revision.origin is None)
    lines += [
        '\n## Summary',
        f'- **Total Objects**: {len(objects)}',
        f"- **By Type**: {', '.join(f'{key}: {value}' for key, value in sorted(count_by_type.items()))}",
        f"- **By Schema**: {', '.join(f'{key}: {value}' for key, value in sorted(count_by_schema.items()))}",
    ]
    if adhoc_update_count:
        lines.append(f'- **Updates**: {update_count - adhoc_update_count} migration, {adhoc_update_count} ad-hoc')
    return '\n'.join(lines)


def map_object_to_dashboard_row(db_object: DbObject) -> dict:
    migration_revisions, adhoc_revisions = split_revisions_by_source(db_object)
    return {
        'schema': db_object.schema,
        'object_name': db_object.object_name,
        'object_type': db_object.object_type.value,
        'last_file': db_object.last_revision.sql_file.file_name,
        'last_line': db_object.last_revision.change.start_line,
        'last_operation': db_object.last_revision.change.operation.value,
        'update_count': len(db_object.revisions),
        'migration_updates': '<br>'.join(format_revision_reference(v) for v in migration_revisions) or '-',
        'adhoc_updates': '<br>'.join(format_revision_reference(v) for v in adhoc_revisions) or '-',
    }


def generate_html(objects: Dict[tuple, DbObject], template: Optional[str]) -> str:
    rows = [map_object_to_dashboard_row(db_object) for db_object in get_sorted_objects(objects)]
    has_adhoc_updates = any(row['adhoc_updates'] != '-' for row in rows)
    if template:
        data_script = (f'function loadData() {{\n            tableData = {json.dumps(rows, indent=12)};\n'
                       f'            filteredData = [...tableData];\n'
                       f'            hasAdhocUpdates = {str(has_adhoc_updates).lower()};\n        }}')
        pattern = r'function loadData\(\) \{[^}]*// For now, using empty array[^}]*\}'
        output, replaced = re.subn(pattern, lambda _: data_script, template)
        if replaced:
            return output
        print('Warning: loadData() not found in the template, using the plain HTML table', file=sys.stderr)

    columns = ['schema', 'object_name', 'object_type', 'last_file', 'last_line', 'update_count',
               'migration_updates', 'adhoc_updates']
    headers = ['Schema', 'Object Name', 'Type', 'Last File', 'Line', 'Updates', 'Migration Updates', 'Ad-hoc Updates']
    lines = ['<!DOCTYPE html>', '<html lang="en">', '<head>', '<meta charset="UTF-8">',
             '<title>Database Objects Tracking</title>',
             '<style>body { font-family: Arial, sans-serif; margin: 20px; } '
             'table { border-collapse: collapse; width: 100%; } '
             'th, td { padding: 8px; text-align: left; border: 1px solid #ddd; vertical-align: top; } '
             'th { background-color: #4CAF50; color: white; } tr:nth-child(even) { background-color: #f2f2f2; }</style>',
             '</head>', '<body>', '<h1>Database Objects Tracking</h1>', '<table>',
             '<thead><tr>' + ''.join(f'<th>{header}</th>' for header in headers) + '</tr></thead>', '<tbody>']
    for row in rows:
        cells = (html.escape(str(row[column])).replace('&lt;br&gt;', '<br>') for column in columns)
        lines.append('<tr>' + ''.join(f'<td>{cell}</td>' for cell in cells) + '</tr>')
    lines += ['</tbody>', '</table>', '</body>', '</html>']
    return '\n'.join(lines)


def format_count(count: int, noun: str) -> str:
    return f'{count} {noun}{"" if count == 1 else "s"}'


def format_location(sql_file: SqlFile, line: Optional[int]) -> str:
    return sql_file.file_name if line is None else f'{sql_file.file_name}:{line}'


def generate_revision_list(db_object: DbObject, has_components: bool) -> str:
    lines = [f'{db_object.display_name} ({db_object.object_type.value}), {format_count(len(db_object.revisions), "revision")}:']
    labels = {revision: format_release_label(revision.release, has_components) if revision.release else ''
              for revision in db_object.revisions}
    label_width = max(len(label) for label in labels.values())
    for link in db_object.predecessors:
        lines.append(f'  {link.kind} {format_link_object(link, True)} ({format_link_location(link, has_components)})')
    for revision in db_object.revisions:
        change = revision.change
        marker = '*' if revision is db_object.last_revision and not db_object.moved else ' '
        line = f' {marker}{revision.number:>3}  '
        if label_width:
            line += f'{labels[revision]:<{label_width}}  '
        line += f'{change.operation.value:<17} {revision.sql_file.file_name}:{change.start_line}-{change.end_line}'
        if revision.sql_file.source is Source.ADHOC:
            line += '  (ad-hoc)'
        if db_object.object_type in ROUTINE_TYPES:
            signature = format_signature(change.signature)
            line += '  (' + ('all overloads' if signature is None else signature) + ')'
        name = get_revision_name(db_object, revision)
        if name:
            line += f'  as {name}'
        if change.rename_to is not None:
            new_name = change.rename_to
            line += f'  -> {format_object_name(change.object_type, new_name.schema, new_name.object_name, new_name.table_name)}'
        lines.append(line)
    lines.append('  * = definition in effect')
    for link in db_object.successors:
        verb = 'continued as' if link.kind == CONTINUES_DIRECTIVE else 'replaced by'
        lines.append(f'  {verb} {format_link_object(link, False)} ({format_link_location(link, has_components)})')
    return '\n'.join(lines)


def format_link_location(link: ObjectLink, has_components: bool) -> str:
    revision = link.revision
    parts = [link.cause] if link.cause else []
    if revision.release:
        parts.append(format_release_label(revision.release, has_components))
    parts.append(f'{revision.sql_file.file_name}:{revision.change.start_line}')
    return ', '.join(parts)


def get_revisions_by_release(index: ProjectIndex) -> Dict[Release, List[Tuple[DbObject, ObjectRevision]]]:
    """Revisions per version, in run order."""
    revisions_by_release = {}
    for db_object in index.objects.values():
        for revision in db_object.revisions:
            if revision.release and revision.origin is None:
                revisions_by_release.setdefault(revision.release, []).append((db_object, revision))
    for revisions in revisions_by_release.values():
        revisions.sort(key=lambda item: item[1].position)
    return revisions_by_release


def format_release_range(release: Release) -> str:
    start = format_location(release.start_file, release.start_line)
    if release.end_file is None:
        return f'{start} .. (no stop)'
    if release.end_file is release.start_file:
        end = f'{release.end_line}'
        start += '-'
    else:
        end = format_location(release.end_file, release.end_line)
        start += ' .. '
    return start + end + ('' if release.stopped else ' (ended by the next start, no stop)')


def generate_release_list(index: ProjectIndex) -> str:
    if not index.releases:
        return f'No versions: the migrations have no {START_VERSION_FUNCTION} calls.'
    revisions_by_release = get_revisions_by_release(index)
    labels = [format_release_label(release, index.has_components) for release in index.releases]
    label_width = max(len(label) for label in labels)
    lines = []
    for label, release in zip(labels, index.releases):
        count = len(revisions_by_release.get(release, []))
        line = f'  {label:<{label_width}}  {format_count(count, "change"):<12} {format_release_range(release)}'
        if release.title:
            line += f'  "{release.title.splitlines()[0]}"'
        lines.append(line)
    return f'{format_count(len(index.releases), "version")}:\n' + '\n'.join(lines)


def generate_change_list(index: ProjectIndex, point: str) -> str:
    """The object changes of one version (vX) or one migration number (@NNN)."""
    if is_release_point(point):
        release = find_release(index.releases, point)
        changes = get_revisions_by_release(index).get(release, [])
        title = f'{format_release_label(release)}' + (f' "{release.title.splitlines()[0]}"' if release.title else '')
        lines = [title, f'  {format_release_range(release)}']
    elif point.startswith('@'):
        migration_number = parse_migration_point(point)
        changes = sorted(((db_object, revision) for db_object in index.objects.values()
                          for revision in db_object.revisions
                          if revision.sql_file.migration_number == migration_number and revision.origin is None),
                         key=lambda item: item[1].position)
        lines = [f'Migration {point[1:]}']
    else:
        raise ExtractError(f'Invalid point {point} for --changes: use vX or @NNN')
    object_count = len({db_object for db_object, _ in changes})
    lines.append(f'  {format_count(len(changes), "change")} to {format_count(object_count, "object")}:')
    for db_object, revision in changes:
        change = revision.change
        line = (f'    {change.operation.value:<17} {db_object.object_type.value:<17} {db_object.display_name}  '
                f'r{revision.number}  {revision.sql_file.file_name}:{change.start_line}-{change.end_line}')
        if db_object.object_type in ROUTINE_TYPES:
            signature = format_signature(change.signature)
            line += '  (' + ('all overloads' if signature is None else signature) + ')'
        lines.append(line)
    return '\n'.join(lines)


def compare_revisions(db_object: DbObject, from_revision: ObjectRevision, to_revision: ObjectRevision,
                     diff_tool: Optional[str]) -> None:
    left_title = format_revision_title(db_object, from_revision)
    if from_revision is to_revision:
        print(f'No change: both points are {left_title}', file=sys.stderr)
        return
    right_title = format_revision_title(db_object, to_revision)
    left_text = build_revision_text(db_object, from_revision)
    right_text = build_revision_text(db_object, to_revision)
    if not diff_tool:
        sys.stdout.writelines(difflib.unified_diff(
            left_text.splitlines(keepends=True), right_text.splitlines(keepends=True), left_title, right_title))
        return
    directory = get_diff_directory()
    left_path = directory / make_safe_file_name(f'{left_title}.sql')
    right_path = directory / make_safe_file_name(f'{right_title}.sql')
    save_text(str(left_path), left_text)
    save_text(str(right_path), right_text)
    print(f'Comparing {left_title}  ->  {right_title}', file=sys.stderr)
    run_diff_tool(diff_tool, {'left': str(left_path), 'right': str(right_path),
                              'left_title': left_title, 'right_title': right_title})


def parse_arguments(argv: Optional[List[str]]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description='Index database objects in debee migration files; list, show and compare their revisions.',
        epilog='Points: N (revision, 1-based), -N (from the end), @NNN (as of migration NNN), vX or vX:component '
               f'(as of the end of version X). --diff opens {DIFF_TOOL_VARIABLE} (placeholders {{left}} {{right}} '
               '{left_title} {right_title}) or prints a unified diff.')
    commands = parser.add_mutually_exclusive_group()
    commands.add_argument('--list', metavar='OBJECT', help='list the revisions of an object')
    commands.add_argument('--show', metavar='OBJECT', help='print the SQL of an object at one point (--at, default -1)')
    commands.add_argument('--diff', metavar='OBJECT', help='compare an object at two points (--from, --to)')
    commands.add_argument('--versions', action='store_true', help='list the versions (start_version_update calls)')
    commands.add_argument('--changes', metavar='POINT', help='list the object changes of a version (vX) or migration (@NNN)')
    parser.add_argument('--format', choices=['json', 'csv', 'markdown', 'html'], default='json',
                        help='report format (default: json)')
    parser.add_argument('--output', help='report file (default: stdout)')
    parser.add_argument('--type', choices=[object_type.value for object_type in ObjectType],
                        help='object type, when a name is ambiguous')
    parser.add_argument('--at', metavar='POINT', default='-1', help='point for --show (default: -1 = latest revision)')
    parser.add_argument('--from', metavar='POINT', dest='from_point', help='older point for --diff (default: the definition before --to in its line)')
    parser.add_argument('--to', metavar='POINT', dest='to_point', help='newer point for --diff (default: -1 = latest revision)')
    parser.add_argument('--tool', help=f'diff tool command (overrides {DIFF_TOOL_VARIABLE})')
    parser.add_argument('--no-cache', action='store_true', help=f'parse every file, ignore {CACHE_DIRECTORY / CACHE_FILE_NAME}')
    return parser.parse_args(argv)


def configure_output() -> None:
    """Redirected output is UTF-8 like the SQL files, not the Windows ANSI code page."""
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, 'reconfigure') and not stream.isatty():
            stream.reconfigure(encoding='utf-8')


def main(argv: Optional[List[str]] = None) -> int:
    configure_output()
    arguments = parse_arguments(argv)
    try:
        index = extract_index(use_cache=not arguments.no_cache)
        objects = index.objects
        is_report = not (arguments.versions or arguments.changes or arguments.list or arguments.show or arguments.diff)
        print_warnings(index, in_full=is_report)

        if arguments.versions:
            print(generate_release_list(index))
            return 0
        if arguments.changes:
            print(generate_change_list(index, arguments.changes))
            return 0
        if arguments.list or arguments.show or arguments.diff:
            db_object = find_object(objects, arguments.list or arguments.show or arguments.diff, arguments.type)
            if arguments.list:
                print(generate_revision_list(db_object, index.has_components))
            elif arguments.show:
                revision = resolve_revision(db_object, arguments.at, index.releases)
                print(f'-- {format_revision_title(db_object, revision)}', file=sys.stderr)
                sys.stdout.write(build_revision_text(db_object, revision))
            else:
                if arguments.from_point is None and arguments.to_point is None:
                    from_revision, to_revision = get_default_diff_revisions(db_object)
                else:
                    to_revision = resolve_revision(db_object, arguments.to_point or '-1', index.releases)
                    if arguments.from_point is not None:
                        from_revision = resolve_revision(db_object, arguments.from_point, index.releases)
                    else:
                        from_revision = get_previous_revision(db_object, to_revision)
                compare_revisions(db_object, from_revision, to_revision, arguments.tool or read_setting(DIFF_TOOL_VARIABLE))
            return 0

        count_by_type = {}
        for db_object in objects.values():
            count_by_type[db_object.object_type.value] = count_by_type.get(db_object.object_type.value, 0) + 1
        summary = ', '.join(f'{key}: {value}' for key, value in sorted(count_by_type.items()))
        print(f'Found {len(objects)} database objects' + (f' ({summary})' if summary else ''), file=sys.stderr)

        if arguments.format == 'json':
            report = generate_json(objects)
        elif arguments.format == 'csv':
            report = generate_csv(objects)
        elif arguments.format == 'markdown':
            report = generate_markdown(objects)
        else:
            report = generate_html(objects, read_template())

        if arguments.output:
            save_text(arguments.output, report)
            print(f'Output saved to: {arguments.output}', file=sys.stderr)
        else:
            sys.stdout.write(report if report.endswith('\n') else report + '\n')
        return 0
    except ExtractError as error:
        print(f'Error: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
