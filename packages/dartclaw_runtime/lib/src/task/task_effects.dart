part of 'task_service.dart';

/// Operator-safe coordinates. Intent can contain review text, paths and other private data.
typedef TaskEffect = ({
  String id,
  String taskId,
  int version,
  String phase,
  String target,
  String state,
  int revision,
  String? receipt,
});

/// Dispatch boundaries on the installation writer. Checkout alone is proof of no dispatch.
final class TaskEffects {
  final DatabaseBackend _db;
  new(this._db) : _offline = false;
  new offline(PostgresBackend writer) : _db = writer, _offline = true;
  final bool _offline;

  static const _summary = 'id,task_id,version,phase,target,state,revision,receipt';

  static TaskEffect _read(Map<String, Object?> row) => (
    id: row['id'] as String,
    taskId: row['task_id'] as String,
    version: row['version'] as int,
    phase: row['phase'] as String,
    target: row['target'] as String,
    state: row['state'] as String,
    revision: row['revision'] as int,
    receipt: row['receipt'] as String?,
  );

  Future<TaskEffect?> inspect(String id) async {
    final rows = await _db.query('SELECT $_summary FROM task_effects WHERE id=?', [id]);
    return rows.isEmpty ? null : _read(rows.single);
  }

  /// Pending records only. Never return the stored task or review payload.
  Future<List<TaskEffect>> pending({String? taskId}) async => [
    for (final row in await _db.query(
      """SELECT $_summary FROM task_effects
    WHERE state IN ('uncertain','claimed','conflict') ${taskId == null ? '' : 'AND task_id=?'} ORDER BY created_at,id""",
      [?taskId],
    ))
      _read(row),
  ];

  Future<void> requireClear(String taskId, {bool accepting = false}) async {
    if ((await pending(taskId: taskId)).firstOrNull case final effect?) {
      throw StateError('Task effect ${effect.id} requires evidence');
    }
    if (!accepting &&
        (await _db.query(
          "SELECT id FROM task_effects WHERE task_id=? AND phase IN ('merge','pr','push') AND state='confirmed' LIMIT 1",
          [taskId],
        )).isNotEmpty) {
      throw StateError('Task $taskId has a committed acceptance step');
    }
  }

  // The artifact rows cascade. Preserve the completion proof in the same commit as deletion.
  Future<void> _retire(Task task) => _db.transaction((tx) async {
    await TaskEffects(tx).requireClear(task.id);
    if (await tx.execute('DELETE FROM tasks WHERE id=? AND version=? AND status=?', [
          task.id,
          task.version,
          task.status.name,
        ]) !=
        1) {
      throw StateError('Task changed before deletion');
    }
    await tx.execute(
      """INSERT INTO task_effects(id,task_id,version,phase,target,state,revision,intent,created_at,receipt)
      VALUES (?,?,?,'retirement',?,'settled',0,'{}',?,?)""",
      [
        const Uuid().v4(),
        task.id,
        task.version,
        task.id,
        DateTime.timestamp().toIso8601String(),
        task.completedAt?.toUtc().toIso8601String(),
      ],
    );
  });

  /// Missing rows authorize nothing. Only a terminal deletion receipt can outlive its task.
  Future<Map<String, String>> retiredArtifacts(DateTime cutoff) async => {
    for (final row in await _db.query("""
      SELECT task_id,id,receipt FROM task_effects e WHERE phase='retirement' AND state='settled'
      AND receipt IS NOT NULL AND NOT EXISTS(SELECT 1 FROM tasks WHERE id=e.task_id)
    """))
      if (DateTime.parse(row['receipt']! as String).isBefore(cutoff)) row['task_id'] as String: row['id'] as String,
  };

  /// Consume only the receipt that owned this directory after observing its absence.
  Future<void> finishRetirement(String id) async {
    if (await _db.execute(
          "UPDATE task_effects SET state='pruned',revision=revision+1 WHERE id=? AND phase='retirement' AND state='settled'",
          [id],
        ) !=
        1) {
      throw StateError('Task retirement changed');
    }
  }

  Future<bool> hasPush(Task task, String target, String revision) async {
    final rows = await _db.query(
      "SELECT target,receipt FROM task_effects WHERE task_id=? AND version=? AND phase='push' AND state='confirmed'",
      [task.id, task.version],
    );
    if (rows.isEmpty) return false;
    if (rows.single['target'] != target || rows.single['receipt'] != revision) {
      throw StateError('Published task revision changed');
    }
    return true;
  }

  /// Forgets a claim whose operation provably did nothing, so the next attempt can start from another base or target.
  Future<void> release(TaskEffect claim) async {
    await _db.execute("DELETE FROM task_effects WHERE id=? AND state='claimed' AND revision=?", [
      claim.id,
      claim.revision,
    ]);
  }

  /// An offline disposition never dispatches, including a retry of the same disposition.
  Future<TaskEffect> resolve(
    TaskEffect expected, {
    required String operationId,
    required String target,
    String? receipt,
    bool excludedLateCompletion = false,
  }) async {
    if (!_offline || _db is! PostgresBackend || _db.writer?.canDispatch != true) {
      throw StateError('Offline installation writer required');
    }
    if (receipt != null) {
      final valid = switch (expected.phase) {
        'merge' => RegExp(r'^(?:[a-f0-9]{40}|[a-f0-9]{64})$').hasMatch(receipt),
        'pr' => RegExp(
          '^${RegExp.escape(expected.target.split('/pull/:').first)}'
          r'/pull/[1-9]\d*$',
        ).hasMatch(receipt),
        _ => true,
      };
      if (!valid) throw StateError('Invalid Git receipt');
    }
    if (expected.phase == 'worktree' || expected.phase.startsWith('artifact:')) {
      throw StateError('File evidence requires inspection on disk');
    }
    if (const {'merge', 'pr', 'push'}.contains(expected.phase)) {
      final rows = await _db.query('SELECT version FROM tasks WHERE id=?', [expected.taskId]);
      if (rows.singleOrNull?['version'] != expected.version && (await inspect(expected.id))?.state != 'settled') {
        throw StateError('Reviewed task retired');
      }
    }
    if (expected.id != operationId ||
        expected.target != target ||
        expected.state != 'uncertain' ||
        (receipt == null ? !excludedLateCompletion : receipt.trim().isEmpty || excludedLateCompletion)) {
      throw StateError('Inconclusive task evidence');
    }
    final outcomes = switch (expected.phase) {
      'revision' => const {'review', 'interrupted'},
      'worker' => const {'review', 'accepted', 'failed', 'interrupted'},
      _ => null,
    };
    if (outcomes != null && receipt != null && !outcomes.contains(receipt)) {
      throw StateError('Invalid turn result');
    }
    if (receipt != null && expected.phase == 'push') {
      final rows = await _db.query("SELECT intent::jsonb->>'revision' AS oid FROM task_effects WHERE id=?", [
        operationId,
      ]);
      if (rows.single['oid'] != receipt) throw StateError('Mismatched remote commit');
    }
    final state = receipt == null ? 'resumable' : 'confirmed';
    await _db.execute(
      """UPDATE task_effects SET state=?,receipt=?,revision=revision+1
      WHERE id=? AND task_id=? AND version=? AND phase=? AND target=? AND state='uncertain' AND revision=?""",
      [state, receipt, operationId, expected.taskId, expected.version, expected.phase, target, expected.revision],
    );
    final saved = await inspect(operationId);
    if (saved == null ||
        saved.receipt != receipt ||
        saved.target != target ||
        saved.phase != expected.phase ||
        saved.version != expected.version ||
        saved.taskId != expected.taskId) {
      throw StateError('Mismatched task evidence');
    }
    if (saved.state == 'settled' && saved.revision == expected.revision + 2) return saved;
    if (saved.state != state || saved.revision != expected.revision + 1) throw StateError('Stale task evidence');
    await _settleConfirmed(taskId: expected.taskId);
    return (await inspect(operationId))!;
  }

  /// Commit the dispatch boundary before leaving PostgreSQL. Rechecking the task inside the
  /// insert rejects an edit that retired the admitted version while the caller prepared its target.
  Future<TaskEffect> claim(Task task, String phase, String target, {Map<String, Object?> intent = const {}}) async {
    final id = const Uuid().v4();
    final rows = await _db.query(
      """
      INSERT INTO task_effects(id,task_id,version,phase,target,state,revision,intent,created_at)
      SELECT ?,id,?,?,?,'claimed',0,?,? FROM tasks WHERE id=? AND version=? AND status=?
      AND NOT EXISTS (SELECT 1 FROM task_effects WHERE (task_id=? OR target=?) AND state IN ('claimed','uncertain','conflict'))
      ON CONFLICT(task_id,version,phase) DO UPDATE SET state='claimed',revision=task_effects.revision+1
      WHERE task_effects.target=excluded.target AND task_effects.state='resumable'
      AND (task_effects.intent::jsonb - 'feedback')=(excluded.intent::jsonb - 'feedback') RETURNING $_summary""",
      [
        id,
        task.version,
        phase,
        target,
        jsonEncode(intent),
        DateTime.now().toUtc().toIso8601String(),
        task.id,
        task.version,
        task.status.name,
        task.id,
        target,
      ],
    );
    if (rows.isEmpty) throw StateError('Stale task or unresolved $phase on ${task.id}');
    return _read(rows.single);
  }

  /// A receipt survives loss of the next task transition.
  Future<void> confirm(TaskEffect expected, String receipt) async {
    if (receipt.trim().isEmpty ||
        await _db.execute(
              "UPDATE task_effects SET state='confirmed',receipt=?,revision=revision+1 WHERE id=? AND state='claimed' AND revision=?",
              [receipt, expected.id, expected.revision],
            ) !=
            1) {
      throw StateError('Retired task operation ${expected.id}');
    }
  }

  Future<void> settled(String taskId) async {
    await _db.execute(
      """UPDATE task_effects SET state='settled',revision=revision+1
      WHERE task_id=? AND state='confirmed'""",
      [taskId],
    );
  }

  static Future<String> digest(File file) async => (await sha256.bind(file.openRead()).single).toString();

  Future<void> verifyArtifacts(String id, List<TaskArtifact> artifacts) async {
    if (artifacts.isEmpty) return;
    final expected = {
      for (final row in await _db.query(
        "SELECT target,receipt FROM task_effects WHERE task_id=? AND phase LIKE 'artifact:%' AND state='settled'",
        [id],
      ))
        row['target']: row['receipt'],
    };
    for (final artifact in artifacts) {
      if (expected[artifact.path] case final String hash when !await _matches(File(artifact.path), hash)) {
        throw StateError('Missing or changed artifact ${artifact.id} at ${artifact.path}');
      }
    }
  }

  static Future<bool> _matches(File file, String hash) async =>
      await FileSystemEntity.type(file.path, followLinks: false) == FileSystemEntityType.file &&
      await file.parent.resolveSymbolicLinks() == file.parent.path &&
      await digest(file) == hash;

  Future<void> publish(TaskEffect effect) async {
    final rows = await _db.query(
      "SELECT intent FROM task_effects WHERE id=? AND revision=? AND state IN ('claimed','uncertain','conflict')",
      [effect.id, effect.revision],
    );
    if (rows.isEmpty) throw StateError('Retired task file ${effect.id}');
    final data = jsonDecode(rows.single['intent'] as String) as Map<String, dynamic>;
    final expected = data['digest'] as String;
    var matches = false;
    try {
      if (effect.phase == 'worktree') {
        Future<String> git(List<String> args) async {
          final result = await runHostWorktreeGit(
            args,
            projectDir: data['repo'] as String,
            worktreePath: effect.target,
          );
          if (result.exitCode != 0) throw StateError('Could not inspect task checkout');
          return (result.stdout as String).trim();
        }

        matches =
            await git(['symbolic-ref', '--short', 'HEAD']) == data['branch'] &&
            await git(['rev-parse', 'HEAD']) == expected &&
            (await git(['status', '--porcelain', '--untracked-files=all'])).isEmpty;
      } else {
        matches = await _matches(File(effect.target), expected);
      }
    } on Exception {
      matches = false;
    } on StateError {
      matches = false;
    }
    await _db.transaction((tx) async {
      final current = await tx.query('SELECT version,status FROM tasks WHERE id=? FOR UPDATE', [effect.taskId]);
      if (current.singleOrNull?['version'] != effect.version || current.singleOrNull?['status'] != 'running') {
        matches = false;
      }
      if (await tx.execute('UPDATE task_effects SET state=?,receipt=?,revision=revision+1 WHERE id=? AND revision=?', [
            matches ? 'settled' : 'conflict',
            matches ? expected : null,
            effect.id,
            effect.revision,
          ]) !=
          1) {
        throw StateError('Retired file claim');
      }
      if (!matches) return;
      if (effect.phase == 'worktree') {
        await _service.updateFields(
          effect.taskId,
          worktreeJson: {'path': effect.target, 'branch': data['branch'], 'createdAt': data['createdAt']},
          projectId: data['projectId'] as String?,
          expectedVersion: effect.version,
        );
      } else {
        await _service.addArtifact(
          id: effect.id,
          taskId: effect.taskId,
          name: data['name'] as String,
          kind: ArtifactKind.values.byName(data['kind'] as String),
          path: effect.target,
        );
      }
    });
    if (!matches) throw StateError('Unverified task ${effect.phase} at ${effect.target} (${effect.id})');
  }

  late final _service = TaskService(
    DatabaseTaskRepository(_db),
    effects: this,
    agentExecutionRepository: DatabaseAgentExecutionRepository(_db),
    executionTransactor: DatabaseExecutionRepositoryTransactor(_db),
    eventRecorder: TaskEventRecorder(eventService: TaskEventService(_db)),
    reviewFeedback: ReviewFeedbackRepository(_db),
  ).._recovering = true;

  /// Leadership validation runs before ordinary task admission and on every replacement session.
  Future<void> reconcile() async {
    await _db.execute("UPDATE task_effects SET state='uncertain', revision=revision+1 WHERE state='claimed'");
    await _db.execute("""UPDATE task_effects e SET state='conflict',revision=revision+1 FROM tasks t
      WHERE e.task_id=t.id AND e.phase IN ('merge','push','pr') AND e.state='confirmed'
      AND (t.status<>'review' OR t.version<>e.version)""");
    await _db.execute("""UPDATE task_effects e SET state='confirmed',revision=revision+1,
      receipt=coalesce(e.intent::jsonb->>'next','review')
      FROM conversation_attempts a WHERE e.target=a.turn_id AND e.phase IN ('worker','revision')
      AND (e.phase='revision' OR e.intent::jsonb->>'next' IS NOT NULL)
      AND e.state='uncertain' AND a.answer_id IS NOT NULL AND a.completion_position IS NOT NULL""");
    for (final row in await _db.query(
      "SELECT $_summary FROM task_effects WHERE state IN ('uncertain','conflict') AND (phase='worktree' OR phase LIKE 'artifact:%')",
    )) {
      try {
        await publish(_read(row));
      } on StateError {
        // Keep mismatched contents, the expected revision and current task version for later inspection.
      }
    }
    await _settleConfirmed();
  }

  Future<void> _settleConfirmed({String? taskId}) async {
    final service = _service;
    final accepted = await _db.query(
      """SELECT e.id,e.task_id,e.version,e.intent,e.phase,e.receipt FROM task_effects e
      WHERE e.state='confirmed' AND (e.phase IN ('merge','pr') OR (e.phase='push' AND e.intent::jsonb->>'needsPr'='false'))
      ${taskId == null ? '' : 'AND e.task_id=?'}""",
      [?taskId],
    );
    for (final row in accepted) {
      final id = row['task_id'] as String;
      final info = jsonDecode(row['intent'] as String) as Map;
      final data = info['feedback'] as Map;
      if (row['phase'] == 'pr' &&
          (await service.listArtifacts(id)).every((e) => e.kind != ArtifactKind.pr || e.name != 'Pull Request')) {
        await service.addArtifact(
          id: row['id'] as String,
          taskId: id,
          name: 'Pull Request',
          kind: ArtifactKind.pr,
          path: row['receipt'] as String,
        );
      }
      final resolver = data['resolver'] as Map;
      final now = DateTime.parse(data['createdAt'] as String);
      await service.transition(
        id,
        TaskStatus.accepted,
        expectedVersion: row['version'] as int,
        trigger: 'restart',
        now: now,
        feedback: ReviewFeedback(
          id: data['id'] as String,
          taskId: id,
          runId: data['runId'] as String?,
          projectId: data['projectId'] as String?,
          resolution: ReviewFeedbackResolution.accept,
          text: data['text'] as String,
          createdAt: now,
          resolver: ReviewResolver(
            kind: ReviewResolverKind.values.byName(resolver['kind'] as String),
            surface: data['surface'] as String,
            id: resolver['id'] as String?,
            displayName: resolver['displayName'] as String?,
          ),
        ),
      );
    }
    final running = await _db.query(
      """SELECT t.id,t.version,t.workflow_run_id,e.receipt
      FROM tasks t LEFT JOIN task_effects e ON e.task_id=t.id AND e.phase IN ('worker','revision') AND e.state='confirmed'
      WHERE (t.status='running' OR (t.status='interrupted' AND e.receipt IS NOT NULL AND t.version=e.version+1))
      ${taskId == null ? '' : 'AND t.id=?'}""",
      [?taskId],
    );
    for (final row in running) {
      final id = row['id'] as String;
      if (row['workflow_run_id'] case final String runId) {
        final run = await DatabaseWorkflowRunRepository(_db).getById(runId);
        if (run == null) continue;
        try {
          await WorkflowEffects(_db).requireSettled(runId, recovering: true);
        } on StateError {
          continue;
        }
      }
      if ((await pending(taskId: id)).any((e) => e.state == 'conflict')) continue;
      final receipt = row['receipt'] as String?;
      final next = receipt == null ? TaskStatus.interrupted : TaskStatus.values.byName(receipt);
      final current = (await service.get(id))!;
      final now = DateTime.now().toUtc();
      await service.transition(
        id,
        next,
        expectedVersion: row['version'] as int,
        trigger: 'restart',
        configJson: {...current.configJson}..remove('pushBackComment'),
        now: now,
        feedback: next == TaskStatus.accepted
            ? ReviewFeedback(
                id: const Uuid().v4(),
                taskId: id,
                runId: current.workflowRunId,
                projectId: current.projectId,
                resolution: ReviewFeedbackResolution.accept,
                resolver: systemReviewResolver,
                createdAt: now,
              )
            : null,
      );
    }
  }
}
