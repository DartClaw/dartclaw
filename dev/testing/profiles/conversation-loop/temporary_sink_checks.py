#!/usr/bin/env python3
import json
import os
import pathlib
import subprocess
import sys


data_dir = pathlib.Path(sys.argv[1])
temporary_id = sys.argv[2]
ordinary_id = sys.argv[3]
server_log = pathlib.Path(sys.argv[4])
backend = sys.argv[5]
phase = sys.argv[6]
ordinary_container = sys.argv[7] if len(sys.argv) > 7 else ''
temporary_markers = (
    'TEMPORARY_TURN_ONE',
    'TEMPORARY_TURN_TWO',
    'TEMPORARY_ATTACHMENT_MARKER',
    'TEMPORARY_TOOL_DETAIL_MARKER',
    'TEMPORARY_TOOL_REPLY_MARKER',
    'TEMPORARY_LINEAGE_MARKER',
    'TEMPORARY_PENDING_TOOL_MARKER',
    'TEMPORARY_ACTIVE_REPLY_MARKER',
    'TEMPORARY_QUEUED_INPUT_MARKER',
    'TEMPORARY_QUEUED_REPLY_MARKER',
    'TEMPORARY_DURABLE_SINK_MARKER',
)
results = {}


def require(condition, surface, detail):
    if not condition:
        raise SystemExit(f'{surface}: {detail}')
    results[surface] = detail


def text(path):
    return path.read_text(errors='replace')


def tree_text(root):
    chunks = []
    if not root.exists():
        return ''
    for path in root.rglob('*'):
        if path.is_file():
            chunks.append(path.read_bytes().decode('utf-8', errors='ignore'))
    return '\n'.join(chunks)


def postgres_rows(query):
    completed = subprocess.run(
        [
            'psql',
            os.environ['DARTCLAW_POSTGRES_URL'],
            '-X',
            '--no-align',
            '--tuples-only',
            '--set',
            'ON_ERROR_STOP=1',
            '--command',
            query,
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return [json.loads(line) for line in completed.stdout.splitlines() if line]


session_ids = {row['id'] for row in postgres_rows("SELECT json_build_object('id', id)::text FROM sessions")}
message_rows = postgres_rows(
    "SELECT json_build_object('session_id', session_id, 'id', id, 'role', role, 'content', content)::text "
    'FROM messages ORDER BY session_id, cursor'
)
submissions = postgres_rows(
    "SELECT json_build_object('session_id', session_id, 'submission_id', submission_id)::text "
    'FROM conversation_attempts'
)
attachment_rows = postgres_rows(
    "SELECT json_build_object('session_id', u.session_id, 'id', f.id, 'manifest', f.manifest)::text "
    'FROM attachment_uses u JOIN attachment_files f ON f.id = u.attachment_id'
)
usage_keys = {
    row['key']
    for row in postgres_rows(
        "SELECT json_build_object('key', key)::text FROM server_kv WHERE starts_with(key, 'session_cost:')"
    )
}
ordinary_messages = [row for row in message_rows if row['session_id'] == ordinary_id]
ordinary_message_ids = [row['id'] for row in ordinary_messages if row['role'] in ('user', 'assistant')]
temporary_rows = json.loads(text(pathlib.Path(sys.argv[4]).parent / 'temporary-messages.json'))
branch_session = json.loads(text(pathlib.Path(sys.argv[4]).parent / 'temporary-branch-session.json'))
branch_rows = json.loads(text(pathlib.Path(sys.argv[4]).parent / 'temporary-branch-messages.json'))
temporary_session_ids = {temporary_id, branch_session['id']}
temporary_message_ids = [
    row['id']
    for row in [*temporary_rows, *branch_rows]
    if row.get('role') in ('user', 'assistant')
]

require(ordinary_id in session_ids and not session_ids & temporary_session_ids, 'session-meta', 'ordinary session row present; temporary rows absent')
require(
    any('ORDINARY_TURN_CONTROL' in row['content'] for row in ordinary_messages)
    and not any(marker in row['content'] for row in message_rows for marker in temporary_markers),
    'messages',
    'ordinary transcript present; temporary transcript absent',
)
require(
    {'session_id': ordinary_id, 'submission_id': 'ordinary-replay-control'} in submissions
    and all(row['session_id'] not in temporary_session_ids for row in submissions),
    'conversation-state',
    'ordinary submission persisted; temporary submissions absent',
)
attachment_files = data_dir / 'attachments'
require(
    any(
        row['session_id'] == ordinary_id
        and 'ordinary-control.txt' in row['manifest']
        and 'ORDINARY_ATTACHMENT_CONTROL' in text(attachment_files / row['id'])
        for row in attachment_rows
    )
    and all(row['session_id'] not in temporary_session_ids for row in attachment_rows)
    and not any(marker in tree_text(attachment_files) for marker in temporary_markers),
    'attachments',
    'ordinary attachment bytes and metadata persisted; temporary attachments absent',
)
require(
    f'session_cost:{ordinary_id}' in usage_keys
    and not any(f'session_cost:{session_id}' in usage_keys for session_id in temporary_session_ids),
    'usage-kv',
    'ordinary usage key present; temporary keys absent',
)

if backend == 'postgres':
    lexical = postgres_rows(
        "SELECT json_build_object('session_id', session_id, 'message_id', message_id, 'text', text)::text "
        'FROM conversation_chunks ORDER BY id'
    )
    require(
        any(row['session_id'] == ordinary_id and 'ORDINARY_TURN_CONTROL' in row['text'] for row in lexical)
        and all(row['session_id'] not in temporary_session_ids for row in lexical)
        and not any(marker in row['text'] for row in lexical for marker in temporary_markers),
        'conversation-lexical-index',
        'ordinary PostgreSQL lexical row present; temporary rows absent',
    )
    memory_lexical = postgres_rows(
        "SELECT json_build_object('document_id', COALESCE(entry_id, id::text), 'text', text)::text "
        'FROM memory_chunks ORDER BY id'
    )
    require(
        not any(marker in row['text'] for row in memory_lexical for marker in temporary_markers),
        'memory-lexical-index',
        'temporary rows absent',
    )
    vectors = postgres_rows(
        "SELECT json_build_object('document_id', document_id)::text "
        'FROM conversation_vectors ORDER BY document_id, chunk_index'
    )
    vector_ids = {row['document_id'] for row in vectors}
    require(
        any(message_id in vector_ids for message_id in ordinary_message_ids)
        and not any(message_id in vector_ids for message_id in temporary_message_ids),
        'conversation-vector-index',
        'ordinary PostgreSQL conversation vector present; temporary vectors absent',
    )
    memory_vectors = postgres_rows(
        "SELECT json_build_object('document_id', document_id)::text "
        'FROM memory_vectors ORDER BY document_id, chunk_index'
    )
    memory_vector_ids = {row['document_id'] for row in memory_vectors}
    observation = json.loads(text(pathlib.Path(sys.argv[4]).parent / 'ordinary-memory-control.json'))
    ordinary_memory_id = json.loads(observation['result']['content'][0]['text'])['locator']
    require(ordinary_memory_id in memory_vector_ids, 'memory-vector-index', 'ordinary observation vector present')
    kg_rows = postgres_rows(
        "SELECT json_build_object('entity', entity, 'predicate', predicate, 'value', value, 'source', source)::text "
        'FROM kg_facts ORDER BY id'
    )
    require(
        any(
            row['entity'] == 'ordinary_kg_control'
            and row['predicate'] == 'status'
            and row['value'] == 'published'
            for row in kg_rows
        )
        and not any(marker.lower() in json.dumps(row).lower() for row in kg_rows for marker in temporary_markers),
        'shared-kg',
        'ordinary fact present; temporary facts absent',
    )
else:
    raise SystemExit(f'unsupported backend: {backend}')

personal_memory = tree_text(data_dir / 'workspace' / 'memory')
require('ORDINARY_TURN_CONTROL' in personal_memory and not any(marker in personal_memory for marker in temporary_markers), 'daily-log', 'ordinary daily-log record present; temporary records absent')
require('ORDINARY_MEMORY_CONTROL' in personal_memory, 'personal-memory', 'ordinary canonical memory observation present; temporary capture absent')
wiki = tree_text(data_dir / 'workspace' / 'wiki')
require('ORDINARY_WIKI_CONTROL' in wiki and not any(marker in wiki for marker in temporary_markers), 'shared-wiki', 'ordinary published wiki page present; temporary publication absent')
inbox = '\n'.join(tree_text(data_dir / 'workspace' / folder) for folder in ('inbox', 'processed', 'quarantine', 'skipped'))
require('ORDINARY_INBOX_CONTROL' in inbox and not any(marker in inbox for marker in temporary_markers), 'knowledge-inbox', 'ordinary inbox control present; temporary ingestion absent')
audit = '\n'.join(text(path) for path in data_dir.glob('audit-*.ndjson'))
require('ORDINARY_KG_CONTROL' in audit and not any(marker in audit for marker in temporary_markers), 'audit-log', 'ordinary opaque operation present; temporary content absent')
log = text(server_log)
require('ORDINARY_PROCESS_CONTROL' in log and not any(marker in log for marker in temporary_markers), 'process-log', 'configured process control present; conversation content absent')
provider_home = tree_text(data_dir / 'containers' / ordinary_container)
provider_states = tree_text(data_dir / 'containers')
require(
    (phase not in ('before-queue', 'after-queue', 'after-boundary') or 'ORDINARY_TURN_CONTROL' in provider_home)
    and not any(marker in provider_states for marker in temporary_markers),
    'provider-home',
    'ordinary host-backed provider state present while live; temporary provider state absent',
)
replay = json.loads(text(pathlib.Path(sys.argv[4]).parent / 'ordinary-replay.json'))
require(replay.get('replayed') is True, 'replay', 'ordinary idempotent replay control observed')

print(json.dumps({'backend': backend, 'surfaces': results}, indent=2, sort_keys=True))
