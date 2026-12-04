#!/usr/bin/env python3
"""extract-db-objects - index the database objects defined in debee migration files.

Reads the migration files of the current folder (NNN_*.sql, the 9N_*.sql post-update scripts and
999-examples.sql) and every .sql file under DBADHOCDIRECTORY, splits them into SQL statements and
records every CREATE / ALTER / DROP of a schema, table, view, materialized view, index, function,
procedure or trigger with its file and line range. An object's changes are its versions.

  python extract-db-objects.py --format json --output db-objects.json   # report: json, csv, markdown, html
  python extract-db-objects.py --list auth.get_user                     # versions of one object
  python extract-db-objects.py --show auth.get_user --version 2         # SQL of one version (default: latest)
  python extract-db-objects.py --diff auth.user_info --from @040        # compare two versions

The SQL is never copied into the index: versions point into the files and are cut out when shown or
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

PARSER_VERSION = 1  # bump when parsing changes: invalidates every cached file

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
    """A problem the user has to fix (unknown object, bad version, unreadable file)."""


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
class SqlFile:
    path: Path
    file_name: str  # as reported: the name of a migration, the relative path of an ad-hoc script
    source: Source
    migration_number: Optional[int] = None  # NNN of NNN_*.sql


@dataclass
class ObjectVersion:
    number: int
    sql_file: SqlFile
    change: ObjectChange


@dataclass
class DbObject:
    object_type: ObjectType
    schema: str
    object_name: str
    table_name: Optional[str] = None
    versions: List[ObjectVersion] = field(default_factory=list)
    last_version: Optional[ObjectVersion] = None  # the definition in effect (see build_objects)
    live_overloads: Dict[Optional[Tuple[str, ...]], ObjectVersion] = field(default_factory=dict, repr=False)

    @property
    def display_name(self) -> str:
        if self.table_name:
            return f'{self.schema}.{self.table_name}.{self.object_name}'
        if self.object_type is ObjectType.SCHEMA:
            return self.object_name
        return f'{self.schema}.{self.object_name}'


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


def parse_signature(argument_list_tokens: List[Token], object_type: ObjectType) -> Tuple[str, ...]:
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
    types = (normalize_argument_type(argument, object_type) for argument in arguments)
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


def parse_sql_changes(content: str) -> List[ObjectChange]:
    """All object changes in one file. Every file starts with the default search_path: debee runs
    each file in its own psql session."""
    changes = []
    default_schema = DEFAULT_SCHEMA
    for statement in split_sql_statements(content):
        if TokenCursor(statement.tokens).is_words('do'):
            changes.extend(parse_do_block(statement, default_schema))
            continue
        statement_changes, default_schema = parse_statement(statement, default_schema)
        changes.extend(statement_changes)
    return changes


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


def format_version_reference(version: ObjectVersion) -> str:
    """file:line:OPERATION — the format the HTML dashboard parses."""
    return f'{version.sql_file.file_name}:{version.change.start_line}:{version.change.operation.value}'


def format_version_title(db_object: DbObject, version: ObjectVersion) -> str:
    change = version.change
    return f'{db_object.display_name} v{version.number} - {version.sql_file.file_name}:{change.start_line}-{change.end_line}'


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


def extract_file_changes(sql_files: List[SqlFile], use_cache: bool) -> Dict[str, List[ObjectChange]]:
    """Object changes per file; files whose content hash is in the cache are not parsed again."""
    cache = read_cache() if use_cache else {}
    cached_files = cache.get('files', {})
    new_cache_files = {}
    changes_by_file = {}
    parsed_count = 0
    for sql_file in sql_files:
        content = read_file_bytes(sql_file.path)
        content_hash = hashlib.sha256(content).hexdigest()
        cached = cached_files.get(sql_file.file_name)
        if cached and cached.get('sha256') == content_hash:
            changes = [map_record_to_change(record) for record in cached['changes']]
        else:
            changes = parse_sql_changes(decode_sql(content))
            parsed_count += 1
        changes_by_file[sql_file.file_name] = changes
        new_cache_files[sql_file.file_name] = {
            'sha256': content_hash, 'changes': [map_change_to_record(change) for change in changes]}
    print(f'Scanned {len(sql_files)} SQL files ({parsed_count} parsed, {len(sql_files) - parsed_count} from cache)',
          file=sys.stderr)
    if use_cache and (parsed_count or set(cached_files) != set(new_cache_files)):
        save_cache({'parser_version': PARSER_VERSION, 'files': new_cache_files})
    return changes_by_file


def build_objects(sql_files: List[SqlFile], changes_by_file: Dict[str, List[ObjectChange]]) -> Dict[tuple, DbObject]:
    """Every object with its versions in run order. A routine's last version is the newest
    definition of an overload that still exists: dropping one overload doesn't hide the others."""
    objects = {}
    for sql_file in sql_files:
        for change in changes_by_file[sql_file.file_name]:
            key = (change.schema, change.object_name, change.object_type.value, change.table_name or '')
            db_object = objects.get(key)
            if db_object is None:
                db_object = objects[key] = DbObject(change.object_type, change.schema, change.object_name,
                                                    change.table_name)
            version = ObjectVersion(len(db_object.versions) + 1, sql_file, change)
            db_object.versions.append(version)
            db_object.last_version = version

            if change.object_type in ROUTINE_TYPES:
                live_overloads = db_object.live_overloads
                if change.operation is not Operation.DROP:
                    live_overloads.pop(change.signature, None)
                    live_overloads[change.signature] = version
                elif change.signature is None:
                    live_overloads.clear()
                else:
                    live_overloads.pop(change.signature, None)
                    if live_overloads:
                        db_object.last_version = list(live_overloads.values())[-1]
    return objects


def extract_objects(use_cache: bool) -> Tuple[List[SqlFile], Dict[tuple, DbObject]]:
    sql_files = get_sql_files(read_setting(ADHOC_DIRECTORY_VARIABLE))
    changes_by_file = extract_file_changes(sql_files, use_cache)
    return sql_files, build_objects(sql_files, changes_by_file)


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


def resolve_version(db_object: DbObject, point: str) -> ObjectVersion:
    """A version from N (1-based), -N (from the end) or @NNN (the last version as of migration NNN)."""
    versions = db_object.versions
    if point.startswith('@'):
        if not point[1:].isdigit():
            raise ExtractError(f'Invalid version {point}: use N, -N or @NNN')
        migration_number = int(point[1:])
        candidates = [version for version in versions
                      if version.sql_file.migration_number is not None
                      and version.sql_file.migration_number <= migration_number]
        if not candidates:
            raise ExtractError(f'{db_object.display_name} does not exist yet as of migration {point[1:]}')
        return candidates[-1]
    try:
        number = int(point)
    except ValueError:
        raise ExtractError(f'Invalid version {point}: use N, -N or @NNN')
    index = number - 1 if number > 0 else len(versions) + number
    if number == 0 or not 0 <= index < len(versions):
        raise ExtractError(f'{db_object.display_name} has versions 1..{len(versions)}, not {point}')
    return versions[index]


def get_default_diff_versions(db_object: DbObject) -> Tuple[ObjectVersion, ObjectVersion]:
    """The definition in effect and the version before it — for a routine, the version before it of
    the same overload, so dropping an old overload doesn't hide the change that matters."""
    if len(db_object.versions) < 2:
        raise ExtractError(f'{db_object.display_name} has only one version; nothing to compare')
    current = db_object.last_version
    earlier_versions = db_object.versions[:current.number - 1]
    if not earlier_versions:
        return current, db_object.versions[-1]
    if db_object.object_type in ROUTINE_TYPES:
        same_overload = [version for version in earlier_versions
                         if version.change.signature == current.change.signature]
        if same_overload:
            return same_overload[-1], current
    return earlier_versions[-1], current


def build_version_text(db_object: DbObject, version: ObjectVersion) -> str:
    """The SQL of a version, cut from its file. An ALTER is shown with the statements it builds on
    (back to the last CREATE), so a table's version reads as its definition at that point."""
    first_index = version.number - 1
    if version.change.operation is Operation.ALTER:
        while first_index > 0 and db_object.versions[first_index].change.operation is Operation.ALTER:
            first_index -= 1
    parts = []
    lines_by_path = {}
    for part_version in db_object.versions[first_index:version.number]:
        path = part_version.sql_file.path
        if path not in lines_by_path:
            lines_by_path[path] = read_file_lines(path)
        change = part_version.change
        header = (f'-- v{part_version.number} {part_version.sql_file.file_name}:{change.start_line}-{change.end_line} '
                  f'{change.operation.value}')
        parts.append(header + '\n' + '\n'.join(lines_by_path[path][change.start_line - 1:change.end_line]))
    return '\n\n'.join(parts) + '\n'


# --- I/O -------------------------------------------------------------------


def split_versions_by_source(db_object: DbObject) -> Tuple[List[ObjectVersion], List[ObjectVersion]]:
    migration_versions = [version for version in db_object.versions if version.sql_file.source is Source.MIGRATION]
    adhoc_versions = [version for version in db_object.versions if version.sql_file.source is Source.ADHOC]
    return migration_versions, adhoc_versions


def get_sorted_objects(objects: Dict[tuple, DbObject]) -> List[DbObject]:
    return [objects[key] for key in sorted(objects)]


def map_object_to_json(db_object: DbObject) -> dict:
    last_change = db_object.last_version.change
    record = {
        'schema': db_object.schema,
        'object_name': db_object.object_name,
        'object_type': db_object.object_type.value,
    }
    if db_object.table_name:
        record['table_name'] = db_object.table_name
    record.update({
        'last_update_file': db_object.last_version.sql_file.file_name,
        'last_update_line': last_change.start_line,
        'last_update_end_line': last_change.end_line,
        'last_update_operation': last_change.operation.value,
        'last_update_source': db_object.last_version.sql_file.source.value,
        'total_updates': len(db_object.versions),
        'all_updates': [],
    })
    for version in db_object.versions:
        update = {
            'file': version.sql_file.file_name,
            'line': version.change.start_line,
            'end_line': version.change.end_line,
            'operation': version.change.operation.value,
            'source': version.sql_file.source.value,
        }
        if db_object.object_type in ROUTINE_TYPES:
            update['signature'] = format_signature(version.change.signature)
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
        all_updates = '; '.join(f'{format_version_reference(version)}({version.sql_file.source.value})'
                                for version in db_object.versions)
        last_source = 'Ad-hoc' if db_object.last_version.sql_file.source is Source.ADHOC else 'Migration'
        writer.writerow([db_object.schema, db_object.object_name, db_object.object_type.value,
                         db_object.last_version.sql_file.file_name, db_object.last_version.change.start_line,
                         len(db_object.versions), last_source, all_updates])
    return output.getvalue()


def generate_markdown(objects: Dict[tuple, DbObject]) -> str:
    lines = [
        '# Database Objects Tracking\n',
        '| Schema | Object Name | Type | Last File | Line | Updates | Migration Updates | Ad-hoc Updates |',
        '|--------|-------------|------|-----------|------|---------|------------------|----------------|',
    ]
    for db_object in get_sorted_objects(objects):
        migration_versions, adhoc_versions = split_versions_by_source(db_object)
        migration_text = '<br>'.join(escape_markdown(f'{v.sql_file.file_name}:{v.change.start_line}')
                                     for v in migration_versions) or '-'
        adhoc_text = '<br>'.join(escape_markdown(f'{v.sql_file.file_name}:{v.change.start_line}')
                                 for v in adhoc_versions) or '-'
        lines.append(
            f'| {escape_markdown(db_object.schema)} | {escape_markdown(db_object.object_name)} | '
            f'{db_object.object_type.value} | {escape_markdown(db_object.last_version.sql_file.file_name)} | '
            f'{db_object.last_version.change.start_line} | {len(db_object.versions)} | {migration_text} | {adhoc_text} |')

    count_by_type = {}
    count_by_schema = {}
    adhoc_update_count = 0
    for db_object in objects.values():
        count_by_type[db_object.object_type.value] = count_by_type.get(db_object.object_type.value, 0) + 1
        count_by_schema[db_object.schema] = count_by_schema.get(db_object.schema, 0) + 1
        adhoc_update_count += len(split_versions_by_source(db_object)[1])
    update_count = sum(len(db_object.versions) for db_object in objects.values())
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
    migration_versions, adhoc_versions = split_versions_by_source(db_object)
    return {
        'schema': db_object.schema,
        'object_name': db_object.object_name,
        'object_type': db_object.object_type.value,
        'last_file': db_object.last_version.sql_file.file_name,
        'last_line': db_object.last_version.change.start_line,
        'last_operation': db_object.last_version.change.operation.value,
        'update_count': len(db_object.versions),
        'migration_updates': '<br>'.join(format_version_reference(v) for v in migration_versions) or '-',
        'adhoc_updates': '<br>'.join(format_version_reference(v) for v in adhoc_versions) or '-',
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


def generate_version_list(db_object: DbObject) -> str:
    lines = [f'{db_object.display_name} ({db_object.object_type.value}), {len(db_object.versions)} version{"" if len(db_object.versions) == 1 else "s"}:']
    for version in db_object.versions:
        change = version.change
        marker = '*' if version is db_object.last_version else ' '
        line = (f' {marker}{version.number:>3}  {change.operation.value:<17} '
                f'{version.sql_file.file_name}:{change.start_line}-{change.end_line}')
        if version.sql_file.source is Source.ADHOC:
            line += '  (ad-hoc)'
        if db_object.object_type in ROUTINE_TYPES:
            signature = format_signature(change.signature)
            line += '  (' + ('all overloads' if signature is None else signature) + ')'
        lines.append(line)
    lines.append('  * = definition in effect')
    return '\n'.join(lines)


def compare_versions(db_object: DbObject, from_version: ObjectVersion, to_version: ObjectVersion,
                     diff_tool: Optional[str]) -> None:
    left_text = build_version_text(db_object, from_version)
    right_text = build_version_text(db_object, to_version)
    left_title = format_version_title(db_object, from_version)
    right_title = format_version_title(db_object, to_version)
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
        description='Index database objects in debee migration files; list, show and compare their versions.',
        epilog='Versions: N (1-based), -N (from the end), @NNN (as of migration NNN). '
               f'--diff opens {DIFF_TOOL_VARIABLE} (placeholders {{left}} {{right}} {{left_title}} {{right_title}}) '
               'or prints a unified diff.')
    commands = parser.add_mutually_exclusive_group()
    commands.add_argument('--list', metavar='OBJECT', help='list the versions of an object')
    commands.add_argument('--show', metavar='OBJECT', help='print the SQL of one version (--version, default -1)')
    commands.add_argument('--diff', metavar='OBJECT', help='compare two versions (--from, --to)')
    parser.add_argument('--format', choices=['json', 'csv', 'markdown', 'html'], default='json',
                        help='report format (default: json)')
    parser.add_argument('--output', help='report file (default: stdout)')
    parser.add_argument('--type', choices=[object_type.value for object_type in ObjectType],
                        help='object type, when a name is ambiguous')
    parser.add_argument('--version', default='-1', help='version for --show (default: -1 = latest)')
    parser.add_argument('--from', dest='from_version', help='older version for --diff (default: the one before --to)')
    parser.add_argument('--to', dest='to_version', help='newer version for --diff (default: -1 = latest)')
    parser.add_argument('--tool', help=f'diff tool command (overrides {DIFF_TOOL_VARIABLE})')
    parser.add_argument('--no-cache', action='store_true', help=f'parse every file, ignore {CACHE_DIRECTORY / CACHE_FILE_NAME}')
    return parser.parse_args(argv)


def main(argv: Optional[List[str]] = None) -> int:
    arguments = parse_arguments(argv)
    try:
        _, objects = extract_objects(use_cache=not arguments.no_cache)

        if arguments.list or arguments.show or arguments.diff:
            db_object = find_object(objects, arguments.list or arguments.show or arguments.diff, arguments.type)
            if arguments.list:
                print(generate_version_list(db_object))
            elif arguments.show:
                version = resolve_version(db_object, arguments.version)
                print(f'-- {format_version_title(db_object, version)}', file=sys.stderr)
                sys.stdout.write(build_version_text(db_object, version))
            else:
                if arguments.from_version is None and arguments.to_version is None:
                    from_version, to_version = get_default_diff_versions(db_object)
                else:
                    to_version = resolve_version(db_object, arguments.to_version or '-1')
                    if arguments.from_version is not None:
                        from_version = resolve_version(db_object, arguments.from_version)
                    elif to_version.number > 1:
                        from_version = db_object.versions[to_version.number - 2]
                    else:
                        raise ExtractError(f'v1 is the first version of {db_object.display_name}; nothing before it')
                compare_versions(db_object, from_version, to_version, arguments.tool or read_setting(DIFF_TOOL_VARIABLE))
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
