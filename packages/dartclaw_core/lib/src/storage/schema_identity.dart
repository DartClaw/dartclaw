/// A required database column, compared independently of ordinal position.
final class SchemaColumn {
  /// Creates a required column descriptor.
  const new(this.name, this.type, {this.notNull = false, this.defaultValue, this.primaryKey = false});

  /// Column name.
  final String name;

  /// Declared SQL type.
  final String type;

  /// Whether the declaration includes `NOT NULL`.
  final bool notNull;

  /// Declared default expression, or `null` when none is declared.
  final String? defaultValue;

  /// Whether the column participates in the primary key.
  final bool primaryKey;
}

/// A required database table and its required columns.
final class SchemaTable {
  /// Creates a required table descriptor.
  const new(this.name, this.columns);

  /// Table name.
  final String name;

  /// Columns required by the running release.
  final List<SchemaColumn> columns;
}

/// A required conventional database index.
final class SchemaIndex {
  /// Creates a required index descriptor.
  const new(this.name, this.table, this.columns, {this.unique = false});

  /// Index name.
  final String name;

  /// Indexed table.
  final String table;

  /// Indexed columns in key order.
  final List<String> columns;

  /// Whether the index is unique.
  final bool unique;
}

/// Required-only structural identity for one store.
///
/// Extra objects and columns do not affect compatibility. This lets a store
/// retain unused columns while still requiring every object the runtime reads.
final class SchemaIdentity {
  /// Creates one backend-owned required-object manifest.
  const new({required this.tables, required this.indexes, required this.bootstrapStatements});

  /// The one schema epoch understood by this release.
  static const currentEpoch = 1;

  /// Required identity for the authoritative task store.
  static const tasks = SchemaIdentity(tables: _taskTables, indexes: _taskIndexes, bootstrapStatements: _taskBootstrap);

  /// Required single-column references to the target's id, with PostgreSQL confdeltype.
  static const taskForeignKeys = {
    (table: 'workflow_step_executions', column: 'task_id', target: 'tasks', onDelete: 'c'),
    (table: 'workflow_step_executions', column: 'agent_execution_id', target: 'agent_executions', onDelete: 'a'),
    (table: 'tasks', column: 'agent_execution_id', target: 'agent_executions', onDelete: 'r'),
    (table: 'task_artifacts', column: 'task_id', target: 'tasks', onDelete: 'c'),
  };

  /// Required identity for the derived search store.
  static const search = SchemaIdentity(
    tables: _searchTables,
    indexes: _searchIndexes,
    bootstrapStatements: _searchBootstrap,
  );

  /// Required identity for the derived vector store.
  static const vectors = SchemaIdentity(
    tables: _vectorTables,
    indexes: _vectorIndexes,
    bootstrapStatements: _vectorBootstrap,
  );

  /// Required tables.
  final List<SchemaTable> tables;

  /// Required conventional indexes.
  final List<SchemaIndex> indexes;

  /// PostgreSQL statements that create the complete current structure.
  final List<String> bootstrapStatements;
}

const createEvidenceRecords = '''CREATE TABLE evidence_records (
    source TEXT NOT NULL, external_id TEXT NOT NULL, title TEXT, body TEXT NOT NULL,
    url TEXT NOT NULL, author TEXT NOT NULL, created_at TEXT NOT NULL,
    domains TEXT[] NOT NULL DEFAULT '{}', metadata TEXT NOT NULL DEFAULT '{}',
    content_hash TEXT NOT NULL, tombstoned_at TEXT, PRIMARY KEY (source, external_id)
  )''';

const _taskTables = [
  SchemaTable('agent_executions', [
    SchemaColumn('id', 'TEXT', notNull: true, primaryKey: true),
    SchemaColumn('session_id', 'TEXT'),
    SchemaColumn('provider', 'TEXT'),
    SchemaColumn('model', 'TEXT'),
    SchemaColumn('workspace_dir', 'TEXT'),
    SchemaColumn('container_json', 'TEXT'),
    SchemaColumn('budget_tokens', 'INTEGER'),
    SchemaColumn('harness_meta_json', 'TEXT'),
    SchemaColumn('started_at', 'TEXT'),
    SchemaColumn('completed_at', 'TEXT'),
  ]),
  SchemaTable('workflow_step_executions', [
    SchemaColumn('task_id', 'TEXT', primaryKey: true),
    SchemaColumn('agent_execution_id', 'TEXT', notNull: true),
    SchemaColumn('workflow_run_id', 'TEXT', notNull: true),
    SchemaColumn('step_index', 'INTEGER', notNull: true),
    SchemaColumn('step_id', 'TEXT', notNull: true),
    SchemaColumn('step_type', 'TEXT'),
    SchemaColumn('git_json', 'TEXT'),
    SchemaColumn('provider_session_id', 'TEXT'),
    SchemaColumn('structured_schema_json', 'TEXT'),
    SchemaColumn('structured_output_json', 'TEXT'),
    SchemaColumn('follow_up_prompts_json', 'TEXT'),
    SchemaColumn('map_iteration_index', 'INTEGER'),
    SchemaColumn('map_iteration_total', 'INTEGER'),
    SchemaColumn('step_token_breakdown_json', 'TEXT'),
  ]),
  SchemaTable('tasks', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('title', 'TEXT', notNull: true),
    SchemaColumn('description', 'TEXT', notNull: true),
    SchemaColumn('type', 'TEXT', notNull: true),
    SchemaColumn('status', 'TEXT', notNull: true, defaultValue: "'draft'"),
    SchemaColumn('version', 'INTEGER', notNull: true, defaultValue: '1'),
    SchemaColumn('goal_id', 'TEXT'),
    SchemaColumn('acceptance_criteria', 'TEXT'),
    SchemaColumn('config_json', 'TEXT', notNull: true, defaultValue: "'{}'"),
    SchemaColumn('worktree_json', 'TEXT'),
    SchemaColumn('created_at', 'TEXT', notNull: true),
    SchemaColumn('started_at', 'TEXT'),
    SchemaColumn('completed_at', 'TEXT'),
    SchemaColumn('created_by', 'TEXT'),
    SchemaColumn('agent_execution_id', 'TEXT'),
    SchemaColumn('project_id', 'TEXT'),
    SchemaColumn('workflow_run_id', 'TEXT'),
    SchemaColumn('step_index', 'INTEGER'),
    SchemaColumn('max_retries', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('retry_count', 'INTEGER', notNull: true, defaultValue: '0'),
  ]),
  SchemaTable('task_artifacts', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('task_id', 'TEXT', notNull: true),
    SchemaColumn('name', 'TEXT', notNull: true),
    SchemaColumn('kind', 'TEXT', notNull: true),
    SchemaColumn('path', 'TEXT', notNull: true),
    SchemaColumn('created_at', 'TEXT', notNull: true),
  ]),
  SchemaTable('goals', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('title', 'TEXT', notNull: true),
    SchemaColumn('parent_goal_id', 'TEXT'),
    SchemaColumn('mission', 'TEXT', notNull: true),
    SchemaColumn('created_at', 'TEXT', notNull: true),
    SchemaColumn('max_tokens', 'INTEGER'),
  ]),
  SchemaTable('task_events', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('task_id', 'TEXT', notNull: true),
    SchemaColumn('timestamp', 'TEXT', notNull: true),
    SchemaColumn('kind', 'TEXT', notNull: true),
    SchemaColumn('details', 'TEXT', notNull: true, defaultValue: "'{}'"),
  ]),
  SchemaTable('turns', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('session_id', 'TEXT', notNull: true),
    SchemaColumn('task_id', 'TEXT'),
    SchemaColumn('runner_id', 'INTEGER'),
    SchemaColumn('model', 'TEXT'),
    SchemaColumn('provider', 'TEXT'),
    SchemaColumn('started_at', 'TEXT', notNull: true),
    SchemaColumn('ended_at', 'TEXT', notNull: true),
    SchemaColumn('input_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('output_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('cache_read_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('cache_write_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('is_error', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('error_type', 'TEXT'),
    SchemaColumn('tool_calls', 'TEXT'),
  ]),
  SchemaTable('workflow_runs', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('definition_name', 'TEXT', notNull: true),
    SchemaColumn('status', 'TEXT', notNull: true, defaultValue: "'pending'"),
    SchemaColumn('context_json', 'TEXT', notNull: true, defaultValue: "'{}'"),
    SchemaColumn('variables_json', 'TEXT', notNull: true, defaultValue: "'{}'"),
    SchemaColumn('started_at', 'TEXT', notNull: true),
    SchemaColumn('updated_at', 'TEXT', notNull: true),
    SchemaColumn('completed_at', 'TEXT'),
    SchemaColumn('error_message', 'TEXT'),
    SchemaColumn('total_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('current_step_index', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('definition_json', 'TEXT', notNull: true, defaultValue: "'{}'"),
    SchemaColumn('execution_cursor_json', 'TEXT'),
    SchemaColumn('workflow_worktree_json', 'TEXT'),
    SchemaColumn('origin_json', 'TEXT'),
  ]),
  SchemaTable('workflow_run_migrations', [
    SchemaColumn('name', 'TEXT', primaryKey: true),
    SchemaColumn('applied_at', 'TEXT', notNull: true),
  ]),
  SchemaTable('kg_facts', [
    SchemaColumn('id', 'INTEGER', primaryKey: true),
    SchemaColumn('entity', 'TEXT', notNull: true),
    SchemaColumn('predicate', 'TEXT', notNull: true),
    SchemaColumn('value', 'TEXT', notNull: true),
    SchemaColumn('valid_from', 'TEXT', notNull: true),
    SchemaColumn('valid_to', 'TEXT'),
    SchemaColumn('source', 'TEXT', notNull: true),
    SchemaColumn('owner', 'TEXT'),
    SchemaColumn('invalidated_at', 'TEXT'),
    SchemaColumn('invalidation_reason', 'TEXT'),
    SchemaColumn('created_at', 'TEXT', notNull: true, defaultValue: 'CURRENT_TIMESTAMP::text'),
    SchemaColumn('domains', 'TEXT[]', notNull: true, defaultValue: "'{}'::text[]"),
    SchemaColumn('publication_witness', 'TEXT'),
  ]),
  SchemaTable('evidence_records', [
    SchemaColumn('source', 'TEXT', notNull: true, primaryKey: true),
    SchemaColumn('external_id', 'TEXT', notNull: true, primaryKey: true),
    SchemaColumn('title', 'TEXT'),
    SchemaColumn('body', 'TEXT', notNull: true),
    SchemaColumn('url', 'TEXT', notNull: true),
    SchemaColumn('author', 'TEXT', notNull: true),
    SchemaColumn('created_at', 'TEXT', notNull: true),
    SchemaColumn('domains', 'TEXT[]', notNull: true, defaultValue: "'{}'::text[]"),
    SchemaColumn('metadata', 'TEXT', notNull: true, defaultValue: "'{}'"),
    SchemaColumn('content_hash', 'TEXT', notNull: true),
    SchemaColumn('tombstoned_at', 'TEXT'),
  ]),
  SchemaTable('review_feedback', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('task_id', 'TEXT'),
    SchemaColumn('run_id', 'TEXT'),
    SchemaColumn('project_id', 'TEXT'),
    SchemaColumn('step_id', 'TEXT'),
    SchemaColumn('revision', 'INTEGER'),
    SchemaColumn('resolution', 'TEXT', notNull: true),
    SchemaColumn('text', 'TEXT', notNull: true, defaultValue: "''"),
    SchemaColumn('resolver_kind', 'TEXT', notNull: true),
    SchemaColumn('resolver_id', 'TEXT'),
    SchemaColumn('resolver_name', 'TEXT'),
    SchemaColumn('surface', 'TEXT', notNull: true),
    SchemaColumn('created_at', 'TEXT', notNull: true),
  ]),
  SchemaTable('prompt_job_runs', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('job_id', 'TEXT', notNull: true),
    SchemaColumn('started_at', 'TEXT', notNull: true),
    SchemaColumn('ended_at', 'TEXT'),
    SchemaColumn('status', 'TEXT', notNull: true),
    SchemaColumn('session_id', 'TEXT'),
    SchemaColumn('error', 'TEXT'),
    SchemaColumn('input_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('output_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('cache_read_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('cache_write_tokens', 'INTEGER', notNull: true, defaultValue: '0'),
    SchemaColumn('details', 'TEXT'),
  ]),
  SchemaTable('improvement_proposals', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('project_id', 'TEXT', notNull: true),
    SchemaColumn('run_id', 'TEXT', notNull: true),
    SchemaColumn('pattern', 'TEXT', notNull: true),
    SchemaColumn('problem', 'TEXT', notNull: true),
    SchemaColumn('fix', 'TEXT', notNull: true),
    SchemaColumn('target_kind', 'TEXT', notNull: true),
    SchemaColumn('target', 'TEXT', notNull: true),
    SchemaColumn('cited_runs_json', 'TEXT', notNull: true),
    SchemaColumn('evidence_count', 'INTEGER', notNull: true),
    SchemaColumn('state', 'TEXT', notNull: true, defaultValue: "'open'"),
    SchemaColumn('kind', 'TEXT'),
    SchemaColumn('url', 'TEXT'),
    SchemaColumn('draft_body', 'TEXT'),
    SchemaColumn('remote_status', 'TEXT'),
    SchemaColumn('state_refreshed_at', 'TEXT'),
    SchemaColumn('created_at', 'TEXT', notNull: true),
    SchemaColumn('resolved_at', 'TEXT'),
  ]),
  SchemaTable('improvement_held_patterns', [
    SchemaColumn('id', 'TEXT', primaryKey: true),
    SchemaColumn('project_id', 'TEXT', notNull: true),
    SchemaColumn('pattern', 'TEXT', notNull: true),
    SchemaColumn('target_kind', 'TEXT', notNull: true),
    SchemaColumn('target', 'TEXT', notNull: true),
    SchemaColumn('problem', 'TEXT', notNull: true, defaultValue: "''"),
    SchemaColumn('cited_runs_json', 'TEXT', notNull: true, defaultValue: "'[]'"),
    SchemaColumn('last_rejected_at', 'TEXT'),
    SchemaColumn('updated_at', 'TEXT', notNull: true),
  ]),
  SchemaTable('improvement_signal_reads', [
    SchemaColumn('run_id', 'TEXT', primaryKey: true),
    SchemaColumn('project_id', 'TEXT', notNull: true),
    SchemaColumn('read_until', 'TEXT', notNull: true),
    SchemaColumn('supplied_json', 'TEXT', notNull: true),
    SchemaColumn('read_at', 'TEXT', notNull: true),
    SchemaColumn('completed_at', 'TEXT'),
  ]),
];

const _taskIndexes = [
  SchemaIndex('idx_tasks_status', 'tasks', ['status']),
  SchemaIndex('idx_tasks_type', 'tasks', ['type']),
  SchemaIndex('idx_tasks_status_type', 'tasks', ['status', 'type']),
  SchemaIndex('idx_tasks_workflow_run_id', 'tasks', ['workflow_run_id']),
  SchemaIndex('idx_task_artifacts_task_id', 'task_artifacts', ['task_id']),
  SchemaIndex('idx_agent_executions_session_id', 'agent_executions', ['session_id']),
  SchemaIndex('idx_agent_executions_provider', 'agent_executions', ['provider']),
  SchemaIndex('idx_wse_run_step', 'workflow_step_executions', ['workflow_run_id', 'step_index']),
  SchemaIndex('idx_wse_agent_execution', 'workflow_step_executions', ['agent_execution_id']),
  SchemaIndex('idx_goals_parent', 'goals', ['parent_goal_id']),
  SchemaIndex('idx_task_events_task', 'task_events', ['task_id']),
  SchemaIndex('idx_task_events_task_kind', 'task_events', ['task_id', 'kind']),
  SchemaIndex('idx_task_events_timestamp', 'task_events', ['timestamp']),
  SchemaIndex('idx_turns_session', 'turns', ['session_id']),
  SchemaIndex('idx_turns_task', 'turns', ['task_id']),
  SchemaIndex('idx_turns_started', 'turns', ['started_at']),
  SchemaIndex('idx_turns_model', 'turns', ['model']),
  SchemaIndex('idx_turns_provider', 'turns', ['provider']),
  SchemaIndex('idx_workflow_runs_status', 'workflow_runs', ['status']),
  SchemaIndex('idx_workflow_runs_definition', 'workflow_runs', ['definition_name']),
  SchemaIndex('kg_facts_lookup', 'kg_facts', ['entity', 'predicate', 'valid_from', 'valid_to']),
  SchemaIndex('idx_review_feedback_task', 'review_feedback', ['task_id']),
  SchemaIndex('idx_review_feedback_run', 'review_feedback', ['run_id']),
  SchemaIndex('idx_review_feedback_project', 'review_feedback', ['project_id']),
  SchemaIndex('idx_review_feedback_created', 'review_feedback', ['created_at']),
  SchemaIndex('idx_prompt_job_runs_job', 'prompt_job_runs', ['job_id']),
  SchemaIndex('idx_prompt_job_runs_status', 'prompt_job_runs', ['status']),
  SchemaIndex('idx_prompt_job_runs_started', 'prompt_job_runs', ['started_at']),
  SchemaIndex('idx_improvement_proposals_project_state', 'improvement_proposals', ['project_id', 'state']),
  SchemaIndex('idx_improvement_proposals_run', 'improvement_proposals', ['run_id']),
  SchemaIndex('idx_improvement_proposals_pattern', 'improvement_proposals', [
    'project_id',
    'pattern',
    'target_kind',
    'target',
  ]),
  SchemaIndex('idx_improvement_held_patterns_pattern', 'improvement_held_patterns', [
    'project_id',
    'pattern',
    'target_kind',
    'target',
  ], unique: true),
  SchemaIndex('idx_improvement_signal_reads_project', 'improvement_signal_reads', ['project_id', 'completed_at']),
];

const _taskBootstrap = [
  '''CREATE TABLE agent_executions (id TEXT PRIMARY KEY NOT NULL, session_id TEXT, provider TEXT, model TEXT,
    workspace_dir TEXT, container_json TEXT, budget_tokens bigint, harness_meta_json TEXT, started_at TEXT,
    completed_at TEXT)''',
  '''CREATE TABLE workflow_step_executions (task_id TEXT PRIMARY KEY REFERENCES tasks(id) ON DELETE CASCADE,
    agent_execution_id TEXT NOT NULL REFERENCES agent_executions(id), workflow_run_id TEXT NOT NULL,
    step_index bigint NOT NULL, step_id TEXT NOT NULL, step_type TEXT, git_json TEXT, provider_session_id TEXT,
    structured_schema_json TEXT, structured_output_json TEXT, follow_up_prompts_json TEXT, map_iteration_index bigint,
    map_iteration_total bigint, step_token_breakdown_json TEXT)''',
  '''CREATE TABLE tasks (id TEXT PRIMARY KEY, title TEXT NOT NULL, description TEXT NOT NULL, type TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'draft', version bigint NOT NULL DEFAULT 1, goal_id TEXT, acceptance_criteria TEXT,
    config_json TEXT NOT NULL DEFAULT '{}', worktree_json TEXT, created_at TEXT NOT NULL, started_at TEXT,
    completed_at TEXT, created_by TEXT, agent_execution_id TEXT REFERENCES agent_executions(id) ON DELETE RESTRICT,
    project_id TEXT, workflow_run_id TEXT, step_index bigint, max_retries bigint NOT NULL DEFAULT 0,
    retry_count bigint NOT NULL DEFAULT 0)''',
  'CREATE INDEX idx_tasks_status ON tasks(status)',
  'CREATE INDEX idx_tasks_type ON tasks(type)',
  'CREATE INDEX idx_tasks_status_type ON tasks(status, type)',
  'CREATE INDEX idx_tasks_workflow_run_id ON tasks(workflow_run_id)',
  '''CREATE TABLE task_artifacts (id TEXT PRIMARY KEY, task_id TEXT NOT NULL, name TEXT NOT NULL, kind TEXT NOT NULL,
    path TEXT NOT NULL, created_at TEXT NOT NULL, FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE CASCADE)''',
  'CREATE INDEX idx_task_artifacts_task_id ON task_artifacts(task_id)',
  'CREATE INDEX idx_agent_executions_session_id ON agent_executions(session_id)',
  'CREATE INDEX idx_agent_executions_provider ON agent_executions(provider)',
  'CREATE INDEX idx_wse_run_step ON workflow_step_executions(workflow_run_id, step_index)',
  'CREATE INDEX idx_wse_agent_execution ON workflow_step_executions(agent_execution_id)',
  '''CREATE TABLE goals (id TEXT PRIMARY KEY, title TEXT NOT NULL, parent_goal_id TEXT, mission TEXT NOT NULL,
    created_at TEXT NOT NULL, max_tokens bigint)''',
  'CREATE INDEX idx_goals_parent ON goals(parent_goal_id)',
  '''CREATE TABLE task_events (id TEXT PRIMARY KEY, task_id TEXT NOT NULL, timestamp TEXT NOT NULL, kind TEXT NOT NULL,
    details TEXT NOT NULL DEFAULT '{}')''',
  'CREATE INDEX idx_task_events_task ON task_events(task_id)',
  'CREATE INDEX idx_task_events_task_kind ON task_events(task_id, kind)',
  'CREATE INDEX idx_task_events_timestamp ON task_events(timestamp)',
  '''CREATE TABLE turns (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, task_id TEXT, runner_id bigint, model TEXT,
    provider TEXT, started_at TEXT NOT NULL, ended_at TEXT NOT NULL, input_tokens bigint NOT NULL DEFAULT 0,
    output_tokens bigint NOT NULL DEFAULT 0, cache_read_tokens bigint NOT NULL DEFAULT 0,
    cache_write_tokens bigint NOT NULL DEFAULT 0, is_error bigint NOT NULL DEFAULT 0, error_type TEXT, tool_calls TEXT)''',
  'CREATE INDEX idx_turns_session ON turns(session_id)',
  'CREATE INDEX idx_turns_task ON turns(task_id)',
  'CREATE INDEX idx_turns_started ON turns(started_at)',
  'CREATE INDEX idx_turns_model ON turns(model)',
  'CREATE INDEX idx_turns_provider ON turns(provider)',
  '''CREATE TABLE workflow_runs (id TEXT PRIMARY KEY, definition_name TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending', context_json TEXT NOT NULL DEFAULT '{}',
    variables_json TEXT NOT NULL DEFAULT '{}', started_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT,
    error_message TEXT, total_tokens bigint NOT NULL DEFAULT 0, current_step_index bigint NOT NULL DEFAULT 0,
    definition_json TEXT NOT NULL DEFAULT '{}', execution_cursor_json TEXT, workflow_worktree_json TEXT,
    origin_json TEXT)''',
  'CREATE INDEX idx_workflow_runs_status ON workflow_runs(status)',
  'CREATE INDEX idx_workflow_runs_definition ON workflow_runs(definition_name)',
  'CREATE TABLE workflow_run_migrations (name TEXT PRIMARY KEY, applied_at TEXT NOT NULL)',
  '''CREATE TABLE kg_facts (id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, entity TEXT NOT NULL, predicate TEXT NOT NULL,
    value TEXT NOT NULL, valid_from TEXT NOT NULL, valid_to TEXT, source TEXT NOT NULL, owner TEXT,
    invalidated_at TEXT, invalidation_reason TEXT, created_at TEXT NOT NULL DEFAULT (CURRENT_TIMESTAMP::text),
    domains TEXT[] NOT NULL DEFAULT '{}', publication_witness TEXT)''',
  'CREATE INDEX kg_facts_lookup ON kg_facts(entity, predicate, valid_from, valid_to)',
  // No foreign key: feedback rows outlive the tasks and runs they record.
  '''CREATE TABLE review_feedback (id TEXT PRIMARY KEY, task_id TEXT, run_id TEXT, project_id TEXT, step_id TEXT,
    revision bigint, resolution TEXT NOT NULL, text TEXT NOT NULL DEFAULT '', resolver_kind TEXT NOT NULL,
    resolver_id TEXT, resolver_name TEXT, surface TEXT NOT NULL, created_at TEXT NOT NULL)''',
  'CREATE INDEX idx_review_feedback_task ON review_feedback(task_id)',
  'CREATE INDEX idx_review_feedback_run ON review_feedback(run_id)',
  'CREATE INDEX idx_review_feedback_project ON review_feedback(project_id)',
  'CREATE INDEX idx_review_feedback_created ON review_feedback(created_at)',
  // No foreign key: a run record outlives the cron session it names.
  '''CREATE TABLE prompt_job_runs (id TEXT PRIMARY KEY, job_id TEXT NOT NULL, started_at TEXT NOT NULL, ended_at TEXT,
    status TEXT NOT NULL, session_id TEXT, error TEXT, input_tokens bigint NOT NULL DEFAULT 0,
    output_tokens bigint NOT NULL DEFAULT 0, cache_read_tokens bigint NOT NULL DEFAULT 0,
    cache_write_tokens bigint NOT NULL DEFAULT 0, details TEXT)''',
  'CREATE INDEX idx_prompt_job_runs_job ON prompt_job_runs(job_id)',
  'CREATE INDEX idx_prompt_job_runs_status ON prompt_job_runs(status)',
  'CREATE INDEX idx_prompt_job_runs_started ON prompt_job_runs(started_at)',
  // No foreign key on the three improvement tables: a proposal keeps its cited runs after they are deleted.
  '''CREATE TABLE improvement_proposals (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, run_id TEXT NOT NULL,
    pattern TEXT NOT NULL, problem TEXT NOT NULL, fix TEXT NOT NULL, target_kind TEXT NOT NULL, target TEXT NOT NULL,
    cited_runs_json TEXT NOT NULL, evidence_count bigint NOT NULL, state TEXT NOT NULL DEFAULT 'open', kind TEXT,
    url TEXT, draft_body TEXT, remote_status TEXT, state_refreshed_at TEXT, created_at TEXT NOT NULL,
    resolved_at TEXT)''',
  'CREATE INDEX idx_improvement_proposals_project_state ON improvement_proposals(project_id, state)',
  'CREATE INDEX idx_improvement_proposals_run ON improvement_proposals(run_id)',
  '''CREATE INDEX idx_improvement_proposals_pattern
    ON improvement_proposals(project_id, pattern, target_kind, target)''',
  '''CREATE TABLE improvement_held_patterns (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, pattern TEXT NOT NULL,
    target_kind TEXT NOT NULL, target TEXT NOT NULL, problem TEXT NOT NULL DEFAULT '',
    cited_runs_json TEXT NOT NULL DEFAULT '[]', last_rejected_at TEXT, updated_at TEXT NOT NULL)''',
  '''CREATE UNIQUE INDEX idx_improvement_held_patterns_pattern
    ON improvement_held_patterns(project_id, pattern, target_kind, target)''',
  '''CREATE TABLE improvement_signal_reads (run_id TEXT PRIMARY KEY, project_id TEXT NOT NULL,
    read_until TEXT NOT NULL, supplied_json TEXT NOT NULL, read_at TEXT NOT NULL, completed_at TEXT)''',
  'CREATE INDEX idx_improvement_signal_reads_project ON improvement_signal_reads(project_id, completed_at)',
  createEvidenceRecords,
];

const createEvidenceChunks = '''CREATE TABLE evidence_chunks (
    id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, locator TEXT NOT NULL, user_id TEXT NOT NULL,
    text TEXT NOT NULL, chunk_index bigint NOT NULL, created_at TEXT NOT NULL, url TEXT NOT NULL, author TEXT NOT NULL,
    domains TEXT[] NOT NULL DEFAULT '{}', content_tsv tsvector NOT NULL
  )''';

const createEvidenceChunksIndex =
    'CREATE INDEX evidence_chunks_content_tsv_idx ON evidence_chunks USING gin (content_tsv)';

const createEvidenceVectors = '''CREATE TABLE evidence_vectors (user_id TEXT NOT NULL, document_id TEXT NOT NULL,
    chunk_index bigint NOT NULL, content_hash TEXT NOT NULL, model_fingerprint TEXT NOT NULL,
    dimension bigint NOT NULL, embedding public.vector NOT NULL, PRIMARY KEY (user_id, document_id, chunk_index))''';

const createEvidenceVectorsIndex =
    'CREATE INDEX evidence_vectors_lookup_idx '
    'ON evidence_vectors(user_id, model_fingerprint, dimension)';

const _searchTables = [
  SchemaTable('memory_chunks', [
    SchemaColumn('id', 'INTEGER', primaryKey: true),
    SchemaColumn('text', 'TEXT', notNull: true),
    SchemaColumn('chunk_index', 'INTEGER', notNull: true),
    SchemaColumn('source', 'TEXT', notNull: true),
    SchemaColumn('category', 'TEXT'),
    SchemaColumn('created_at', 'TEXT', notNull: true, defaultValue: 'CURRENT_TIMESTAMP::text'),
    SchemaColumn('user_id', 'TEXT', notNull: true, defaultValue: "'owner'"),
    SchemaColumn('role', 'TEXT', notNull: true, defaultValue: "'memory'"),
    SchemaColumn('provenance', 'TEXT', notNull: true, defaultValue: "'unknown'"),
    SchemaColumn('locator', 'TEXT'),
    SchemaColumn('entry_id', 'TEXT'),
    SchemaColumn('entry_revision', 'INTEGER'),
    SchemaColumn('content_tsv', 'TSVECTOR', notNull: true),
  ]),
  SchemaTable('conversation_chunks', [
    SchemaColumn('id', 'INTEGER', primaryKey: true),
    SchemaColumn('message_id', 'TEXT', notNull: true),
    SchemaColumn('user_id', 'TEXT', notNull: true),
    SchemaColumn('text', 'TEXT', notNull: true),
    SchemaColumn('chunk_index', 'INTEGER', notNull: true),
    SchemaColumn('session_id', 'TEXT', notNull: true),
    SchemaColumn('role', 'TEXT', notNull: true),
    SchemaColumn('created_at', 'TEXT', notNull: true),
    SchemaColumn('content_tsv', 'TSVECTOR', notNull: true),
  ]),
  SchemaTable('evidence_chunks', [
    SchemaColumn('id', 'INTEGER', primaryKey: true),
    SchemaColumn('locator', 'TEXT', notNull: true),
    SchemaColumn('user_id', 'TEXT', notNull: true),
    SchemaColumn('text', 'TEXT', notNull: true),
    SchemaColumn('chunk_index', 'INTEGER', notNull: true),
    SchemaColumn('created_at', 'TEXT', notNull: true),
    SchemaColumn('url', 'TEXT', notNull: true),
    SchemaColumn('author', 'TEXT', notNull: true),
    SchemaColumn('domains', 'TEXT[]', notNull: true, defaultValue: "'{}'::text[]"),
    SchemaColumn('content_tsv', 'TSVECTOR', notNull: true),
  ]),
];

const _searchIndexes = [
  SchemaIndex('memory_chunks_content_tsv_idx', 'memory_chunks', ['content_tsv']),
  SchemaIndex('conversation_chunks_content_tsv_idx', 'conversation_chunks', ['content_tsv']),
  SchemaIndex('evidence_chunks_content_tsv_idx', 'evidence_chunks', ['content_tsv']),
];

const _searchBootstrap = [
  '''CREATE TABLE memory_chunks (id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, text TEXT NOT NULL,
    chunk_index bigint NOT NULL, source TEXT NOT NULL,
    category TEXT, created_at TEXT NOT NULL DEFAULT (CURRENT_TIMESTAMP::text), user_id TEXT NOT NULL DEFAULT 'owner',
    role TEXT NOT NULL DEFAULT 'memory', provenance TEXT NOT NULL DEFAULT 'unknown', locator TEXT, entry_id TEXT,
    entry_revision bigint, content_tsv tsvector NOT NULL)''',
  'CREATE INDEX memory_chunks_content_tsv_idx ON memory_chunks USING gin (content_tsv)',
  '''CREATE TABLE conversation_chunks (id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, message_id TEXT NOT NULL,
    user_id TEXT NOT NULL, text TEXT NOT NULL, chunk_index bigint NOT NULL, session_id TEXT NOT NULL, role TEXT NOT NULL,
    created_at TEXT NOT NULL, content_tsv tsvector NOT NULL)''',
  'CREATE INDEX conversation_chunks_content_tsv_idx ON conversation_chunks USING gin (content_tsv)',
  createEvidenceChunks,
  createEvidenceChunksIndex,
];

const _vectorColumns = [
  SchemaColumn('user_id', 'TEXT', notNull: true, primaryKey: true),
  SchemaColumn('document_id', 'TEXT', notNull: true, primaryKey: true),
  SchemaColumn('chunk_index', 'INTEGER', notNull: true, primaryKey: true),
  SchemaColumn('content_hash', 'TEXT', notNull: true),
  SchemaColumn('model_fingerprint', 'TEXT', notNull: true),
  SchemaColumn('dimension', 'INTEGER', notNull: true),
  SchemaColumn('embedding', 'BLOB', notNull: true),
];

const _vectorTables = [
  SchemaTable('memory_vectors', _vectorColumns),
  SchemaTable('conversation_vectors', _vectorColumns),
  SchemaTable('evidence_vectors', _vectorColumns),
];

const _vectorIndexes = [
  SchemaIndex('memory_vectors_lookup_idx', 'memory_vectors', ['user_id', 'model_fingerprint', 'dimension']),
  SchemaIndex('conversation_vectors_lookup_idx', 'conversation_vectors', ['user_id', 'model_fingerprint', 'dimension']),
  SchemaIndex('evidence_vectors_lookup_idx', 'evidence_vectors', ['user_id', 'model_fingerprint', 'dimension']),
];

const _vectorBootstrap = [
  '''CREATE TABLE memory_vectors (user_id TEXT NOT NULL, document_id TEXT NOT NULL, chunk_index bigint NOT NULL,
    content_hash TEXT NOT NULL, model_fingerprint TEXT NOT NULL, dimension bigint NOT NULL, embedding public.vector NOT NULL,
    PRIMARY KEY (user_id, document_id, chunk_index))''',
  'CREATE INDEX memory_vectors_lookup_idx ON memory_vectors(user_id, model_fingerprint, dimension)',
  '''CREATE TABLE conversation_vectors (user_id TEXT NOT NULL, document_id TEXT NOT NULL,
    chunk_index bigint NOT NULL, content_hash TEXT NOT NULL, model_fingerprint TEXT NOT NULL,
    dimension bigint NOT NULL, embedding public.vector NOT NULL, PRIMARY KEY (user_id, document_id, chunk_index))''',
  '''CREATE INDEX conversation_vectors_lookup_idx
    ON conversation_vectors(user_id, model_fingerprint, dimension)''',
  createEvidenceVectors,
  createEvidenceVectorsIndex,
];
