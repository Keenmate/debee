#!/usr/bin/env python3
"""extract-db-objects - index the database objects defined in debee migration files.

Reads the migration files of the current folder (NNN_*.sql, the 9N_*.sql post-update scripts and
999-examples.sql) and every .sql file under DBADHOCDIRECTORY, splits them into SQL statements and
records every CREATE / ALTER / DROP of a schema, table, view, materialized view, index, function,
procedure or trigger with its file and line range. An object's changes are its revisions. Calls of
start_version_update / stop_version_update mark the versions (releases) of the database; a version
may span several files, and every revision made inside one belongs to it.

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

PARSER_VERSION = 2  # bump when parsing changes: invalidates every cached file

MIGRATION_FILE_PATTERN = re.compile(r'^(\d{3})_.*\.sql$', re.IGNORECASE)
POST_UPDATE_FILE_PATTERN = re.compile(r'^9(\d)_.*\.sql$', re.IGNORECASE)
EXAMPLES_FILE_NAME = '999-examples.sql'

ADHOC_DIRECTORY_VARIABLE = 'DBADHOCDIRECTORY'
DIFF_TOOL_VARIABLE = 'DBDIFFTOOL'
ENV_FILE_NAMES = ('.debee.env', 'debee.env')  # the first file that sets a variable wins

CACHE_DIRECTORY = Path('.debee')
CACHE_FILE_NAME = 'objects-cache.json'
TEMPLATE_PATH = Path('debee') / 'revision_table_template.html'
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

DOLLAR_QUOTE_PATTERN = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*)?\$')
TYPE_MODIFIER_PATTERN = re.compile(r'\s*\(.*?\)')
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
    'bool': 'boolean', 'varchar': 'character varying', 'float8': 'double precision',
    'float4': 'real', 'timestamptz': 'timestamp with time zone', 'decimal': 'numeric',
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


@dataclass
class SqlFile:
    path: Path
    file_name: str  # as reported: the name of a migration, the relative path of an ad-hoc script
    source: Source
    migration_number: Optional[int] = None  # NNN of NNN_*.sql


Position = Tuple[int, int]  # (index of the file in run order, line): orders everything that runs


@dataclass
class Release:
    """One version of the database: from its start_version_update to its stop_version_update, or to
    the next start of the same component when the stop is missing. May span several files."""
    component: str
    version: str
    title: Optional[str]
    start_file: SqlFile
    start_line: int
    end_position: Position
    end_file: Optional[SqlFile] = None  # where it ended; None when it never did
    end_line: Optional[int] = None
    stopped: bool = False  # False: closed by the next start, or still open


@dataclass
class ObjectRevision:
    number: int
    sql_file: SqlFile
    change: ObjectChange
    position: Position = (0, 0)
    release: Optional[Release] = None


@dataclass
class DbObject:
    object_type: ObjectType
    schema: str
    object_name: str
    table_name: Optional[str] = None
    revisions: List[ObjectRevision] = field(default_factory=list)
    last_revision: Optional[ObjectRevision] = None  # the definition in effect (see add_revision)
    live_overloads: Dict[Optional[Tuple[str, ...]], ObjectRevision] = field(default_factory=dict, repr=False)

    @property
    def display_name(self) -> str:
        if self.table_name:
            return f'{self.schema}.{self.table_name}.{self.object_name}'
        if self.object_type is ObjectType.SCHEMA:
            return self.object_name
        return f'{self.schema}.{self.object_name}'


@dataclass
class ProjectIndex:
    sql_files: List[SqlFile]
    objects: Dict[tuple, DbObject]
    releases: List[Release]  # in start order

    @property
    def has_components(self) -> bool:
        """More than one component: labels need the component to be unambiguous."""
        return len({release.component for release in self.releases}) > 1


# --- Helpers ---------------------------------------------------------------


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


def split_sql_statements(content: str, first_line: int = 1) -> List[Statement]:
    """Split SQL text into statements of tokens. Comments, string literals and psql backslash
    commands never produce statements; a dollar-quoted body is one 'body' token holding its text,
    so code inside function bodies is not parsed (DO blocks are, see parse_do_block)."""
    statements = []
    tokens = []
    line = first_line
    last_token_line = first_line
    position = 0
    length = len(content)

    def finish_statement(end_line: int) -> None:
        nonlocal tokens
        if tokens:
            statements.append(Statement(tokens, tokens[0].line, end_line))
            tokens = []

    while position < length:
        character = content[position]
        if character == '\n':
            line += 1
            position += 1
        elif character.isspace():
            position += 1
        elif content.startswith('--', position):
            newline = content.find('\n', position)
            position = length if newline < 0 else newline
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
    return TYPE_ALIASES.get(type_name, type_name)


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
        schema, _ = split_qualified_name(table_parts, default_schema)
        return change(ObjectType.INDEX, schema, index_name)  # an index lives in its table's schema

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


def parse_alter(cursor: TokenCursor, statement: Statement, default_schema: str) -> List[ObjectChange]:
    if cursor.accept_words('materialized', 'view'):
        object_type = ObjectType.MATERIALIZED_VIEW
    else:
        kind = cursor.read_word()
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
    return [ObjectChange(object_type, schema, object_name, Operation.ALTER, statement.start_line, statement.end_line)]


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


def parse_do_block(statement: Statement, default_schema: str) -> List[ObjectChange]:
    """Changes made by a DO block: it runs during the migration, unlike a function body. Finds DDL
    that starts a PL/pgSQL statement (first, or after begin / then / else / loop); DDL built as a
    string for EXECUTE can't be known without running it."""
    body = next((token for token in statement.tokens if token.kind == 'body'), None)
    if body is None:
        return []
    changes = []
    for inner_statement in split_sql_statements(body.text, body.line):
        tokens = inner_statement.tokens
        for index, token in enumerate(tokens):
            if token.kind != 'word' or token.text not in DDL_VERBS:
                continue
            previous = tokens[index - 1] if index else None
            if previous is None or (previous.kind == 'word' and previous.text in PLPGSQL_STATEMENT_STARTERS):
                sub_statement = Statement(tokens[index:], token.line, inner_statement.end_line)
                changes.extend(parse_statement(sub_statement, default_schema)[0])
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


def parse_sql_file(content: str) -> ParsedFile:
    """All object changes and version markers in one file. Every file starts with the default
    search_path: debee runs each file in its own psql session."""
    changes = []
    markers = []
    default_schema = DEFAULT_SCHEMA
    for statement in split_sql_statements(content):
        if TokenCursor(statement.tokens).is_words('do'):
            changes.extend(parse_do_block(statement, default_schema))
            continue
        marker = parse_version_marker(statement)
        if marker is not None:
            markers.append(marker)
            continue
        statement_changes, default_schema = parse_statement(statement, default_schema)
        changes.extend(statement_changes)
    return ParsedFile(changes, markers)


def decode_sql(content: bytes) -> str:
    try:
        return content.decode('utf-8-sig')
    except UnicodeDecodeError:
        return content.decode('latin-1')


def map_change_to_record(change: ObjectChange) -> dict:
    return {
        'object_type': change.object_type.value, 'schema': change.schema, 'object_name': change.object_name,
        'operation': change.operation.value, 'start_line': change.start_line, 'end_line': change.end_line,
        'signature': None if change.signature is None else list(change.signature),
        'table_name': change.table_name,
    }


def map_record_to_change(record: dict) -> ObjectChange:
    return ObjectChange(
        ObjectType(record['object_type']), record['schema'], record['object_name'], Operation(record['operation']),
        record['start_line'], record['end_line'],
        None if record['signature'] is None else tuple(record['signature']), record['table_name'])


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
    for path in Path('.').glob('*.sql'):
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
                                     [map_record_to_marker(record) for record in cached['markers']])
        else:
            parsed_file = parse_sql_file(decode_sql(content))
            parsed_count += 1
        parsed_files[sql_file.file_name] = parsed_file
        new_cache_files[sql_file.file_name] = {
            'sha256': content_hash,
            'changes': [map_change_to_record(change) for change in parsed_file.changes],
            'markers': [map_marker_to_record(marker) for marker in parsed_file.markers],
        }
    print(f'Scanned {len(sql_files)} SQL files ({parsed_count} parsed, {len(sql_files) - parsed_count} from cache)',
          file=sys.stderr)
    if use_cache and (parsed_count or set(cached_files) != set(new_cache_files)):
        save_cache({'parser_version': PARSER_VERSION, 'files': new_cache_files})
    return parsed_files


def add_revision(objects: Dict[tuple, DbObject], revision: ObjectRevision) -> None:
    """Append a revision to its object. A routine's last revision is the newest definition of an
    overload that still exists: dropping one overload doesn't hide the others."""
    change = revision.change
    key = (change.schema, change.object_name, change.object_type.value, change.table_name or '')
    db_object = objects.get(key)
    if db_object is None:
        db_object = objects[key] = DbObject(change.object_type, change.schema, change.object_name, change.table_name)
    revision.number = len(db_object.revisions) + 1
    db_object.revisions.append(revision)
    db_object.last_revision = revision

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


def build_index(sql_files: List[SqlFile], parsed_files: Dict[str, ParsedFile]) -> ProjectIndex:
    """Every object with its revisions in run order, and the versions they belong to. A version runs
    from its start to its stop, or to the next start of its component when the stop is missing;
    only numbered migrations carry versions (post-update and ad-hoc scripts run outside them)."""
    objects = {}
    releases = []
    open_releases = {}  # component -> Release; the last one started is the innermost
    last_migration_index = -1
    for file_index, sql_file in enumerate(sql_files):
        parsed_file = parsed_files[sql_file.file_name]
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
            add_revision(objects, ObjectRevision(0, sql_file, event, position, release))
    for release in open_releases.values():
        release.end_position = (last_migration_index, sys.maxsize)  # never ended: up to the last migration
    return ProjectIndex(sql_files, objects, releases)


def extract_index(use_cache: bool) -> ProjectIndex:
    sql_files = get_sql_files(read_setting(ADHOC_DIRECTORY_VARIABLE))
    return build_index(sql_files, parse_sql_files(sql_files, use_cache))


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


def resolve_revision(db_object: DbObject, point: str, releases: List[Release]) -> ObjectRevision:
    """A revision from N (1-based), -N (from the end), @NNN (the last revision as of migration NNN)
    or vX[:component] (the last revision as of the end of version X)."""
    revisions = db_object.revisions
    if point.startswith('@'):
        migration_number = parse_migration_point(point)
        candidates = [revision for revision in revisions
                      if revision.sql_file.migration_number is not None
                      and revision.sql_file.migration_number <= migration_number]
        if not candidates:
            raise ExtractError(f'{db_object.display_name} does not exist yet as of migration {point[1:]}')
        return candidates[-1]
    if is_release_point(point):
        release = find_release(releases, point)
        candidates = [revision for revision in revisions if revision.position <= release.end_position]
        if not candidates:
            raise ExtractError(f'{db_object.display_name} does not exist yet as of {format_release_label(release)}')
        return candidates[-1]
    try:
        number = int(point)
    except ValueError:
        raise ExtractError(f'Invalid point {point}: use N, -N, @NNN or vX')
    index = number - 1 if number > 0 else len(revisions) + number
    if number == 0 or not 0 <= index < len(revisions):
        raise ExtractError(f'{db_object.display_name} has revisions 1..{len(revisions)}, not {point}')
    return revisions[index]


def get_default_diff_revisions(db_object: DbObject) -> Tuple[ObjectRevision, ObjectRevision]:
    """The definition in effect and the revision before it — for a routine, the revision before it of
    the same overload, so dropping an old overload doesn't hide the change that matters."""
    if len(db_object.revisions) < 2:
        raise ExtractError(f'{db_object.display_name} has only one revision; nothing to compare')
    current = db_object.last_revision
    earlier_revisions = db_object.revisions[:current.number - 1]
    if not earlier_revisions:
        return current, db_object.revisions[-1]
    if db_object.object_type in ROUTINE_TYPES:
        same_overload = [revision for revision in earlier_revisions
                         if revision.change.signature == current.change.signature]
        if same_overload:
            return same_overload[-1], current
    return earlier_revisions[-1], current


def build_revision_text(db_object: DbObject, revision: ObjectRevision) -> str:
    """The SQL of a revision, cut from its file. An ALTER is shown with the statements it builds on
    (back to the last CREATE), so a table's revision reads as its definition at that point."""
    first_index = revision.number - 1
    if revision.change.operation is Operation.ALTER:
        while first_index > 0 and db_object.revisions[first_index].change.operation is Operation.ALTER:
            first_index -= 1
    parts = []
    lines_by_path = {}
    for part_revision in db_object.revisions[first_index:revision.number]:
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
        record['all_updates'].append(update)
    return record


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
        adhoc_update_count += len(split_revisions_by_source(db_object)[1])
    update_count = sum(len(db_object.revisions) for db_object in objects.values())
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
    labels = {id(revision): format_release_label(revision.release, has_components) if revision.release else ''
              for revision in db_object.revisions}
    label_width = max(len(label) for label in labels.values())
    for revision in db_object.revisions:
        change = revision.change
        marker = '*' if revision is db_object.last_revision else ' '
        line = f' {marker}{revision.number:>3}  '
        if label_width:
            line += f'{labels[id(revision)]:<{label_width}}  '
        line += f'{change.operation.value:<17} {revision.sql_file.file_name}:{change.start_line}-{change.end_line}'
        if revision.sql_file.source is Source.ADHOC:
            line += '  (ad-hoc)'
        if db_object.object_type in ROUTINE_TYPES:
            signature = format_signature(change.signature)
            line += '  (' + ('all overloads' if signature is None else signature) + ')'
        lines.append(line)
    lines.append('  * = definition in effect')
    return '\n'.join(lines)


def get_revisions_by_release(index: ProjectIndex) -> Dict[int, List[Tuple[DbObject, ObjectRevision]]]:
    """Revisions per version (keyed by id of the Release), in run order."""
    revisions_by_release = {}
    for db_object in index.objects.values():
        for revision in db_object.revisions:
            if revision.release:
                revisions_by_release.setdefault(id(revision.release), []).append((db_object, revision))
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
        count = len(revisions_by_release.get(id(release), []))
        line = f'  {label:<{label_width}}  {format_count(count, "change"):<12} {format_release_range(release)}'
        if release.title:
            line += f'  "{release.title.splitlines()[0]}"'
        lines.append(line)
    return f'{format_count(len(index.releases), "version")}:\n' + '\n'.join(lines)


def generate_change_list(index: ProjectIndex, point: str) -> str:
    """The object changes of one version (vX) or one migration number (@NNN)."""
    if is_release_point(point):
        release = find_release(index.releases, point)
        changes = get_revisions_by_release(index).get(id(release), [])
        title = f'{format_release_label(release)}' + (f' "{release.title.splitlines()[0]}"' if release.title else '')
        lines = [title, f'  {format_release_range(release)}']
    elif point.startswith('@'):
        migration_number = parse_migration_point(point)
        changes = sorted(((db_object, revision) for db_object in index.objects.values()
                          for revision in db_object.revisions if revision.sql_file.migration_number == migration_number),
                         key=lambda item: item[1].position)
        lines = [f'Migration {point[1:]}']
    else:
        raise ExtractError(f'Invalid point {point} for --changes: use vX or @NNN')
    object_count = len({id(db_object) for db_object, _ in changes})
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
    left_text = build_revision_text(db_object, from_revision)
    right_text = build_revision_text(db_object, to_revision)
    left_title = format_revision_title(db_object, from_revision)
    right_title = format_revision_title(db_object, to_revision)
    if from_revision is to_revision:
        print(f'No change: both points are {left_title}', file=sys.stderr)
        return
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
    parser.add_argument('--from', metavar='POINT', dest='from_point', help='older point for --diff (default: the revision before --to)')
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
                    elif to_revision.number > 1:
                        from_revision = db_object.revisions[to_revision.number - 2]
                    else:
                        raise ExtractError(f'r1 is the first revision of {db_object.display_name}; nothing before it')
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
