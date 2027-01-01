import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowEffects;
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:shelf/shelf.dart';

import '../task/task_service.dart' show TaskEffects;
import '../workspace/managed_memory_policy.dart';
import '../workspace/workspace_service.dart';
import '../api/api_helpers.dart';
import '../auth/request_auth_context.dart';
import '../memory/memory_status_service.dart';
import '../observability/usage_tracker.dart';

/// Read-only operator evidence. Omit receipts, file locators, inputs and free-text diagnostics.
final class OperatorRecovery(final DatabaseBackend db, final DartclawConfig config) {
  UsageTracker get _usage => UsageTracker(
    dataDir: config.server.dataDir,
    kv: KvService.postgres(db),
    timezone: config.governance.budget.timezone,
  );

  KnowledgeImports get _imports => KnowledgeImports(
    db,
    MemoryCorpusService(workspaceDir: config.workspaceDir),
    WikiPageStore(workspaceDir: config.workspaceDir),
  );

  PostgresConversations get _history => PostgresConversations(db, language: config.database.ftsLanguage);

  Future<List<String>> _outstanding() async => [
    for (final item in await ScheduleFires(db).outstanding()) 'schedule:${item.id}',
    for (final item in await TaskEffects(db).pending()) 'task:${item.id}',
    for (final item in await ChannelClaims(db).unresolved()) 'channel:${item.id}',
    for (final item in await _history.unresolvedReviews()) 'review:${item['id']}',
    for (final item in await db.query(
      """SELECT 'workflow:' || id AS ref FROM workflow_effects WHERE state <> 'confirmed'
      UNION ALL SELECT 'provider:' || turn_id FROM provider_operations WHERE dispatch IN ('uncertain','claimed')
      UNION ALL SELECT 'attachment:' || id FROM attachment_files WHERE stage IN ('writing','removing')
      ORDER BY ref""",
    ))
      item['ref']! as String,
  ];

  /// The fingerprint lets an operator compare a protected target without printing a path or context.
  Future<Map<String, Object?>> inspect(String reference) async {
    final owner = reference.split(':').first;
    final id = reference.substring(owner.length + 1);
    String fingerprint(List<Object?> values) =>
        sha256.convert(utf8.encode(jsonEncode([owner, id, ...values]))).toString();

    Map<String, Object?> view(String state, List<Object?> target, {int? revision, String? phase, String? receipt}) {
      final conflict = const {
        'uncertain',
        'claimed',
        'sending',
        'conflict',
        'pending',
        'writing',
        'observing',
        'removing',
      }.contains(state);
      return {
        'owner': owner,
        'id': id,
        'state': state,
        'conflict': conflict,
        'target': fingerprint(target),
        'revision': ?revision,
        'phase': ?phase,
        'proof': switch (owner) {
          'attachment' || 'review' || 'import' => 'verify_destination',
          'workflow' => 'result_or_exclusion',
          _ => 'receipt_or_exclusion',
        },
        if (receipt != null) 'receiptFingerprint': fingerprint([receipt]),
      };
    }

    switch (owner) {
      case 'schedule':
        final item = await ScheduleFires(db).inspect(id);
        if (item != null) {
          return view(
            item.state,
            [item.jobId, item.definition, item.destination],
            revision: item.revision,
            phase: item.phase,
            receipt: item.receipt,
          );
        }
      case 'task':
        final item = await TaskEffects(db).inspect(id);
        if (item != null) {
          return view(
            item.state,
            [item.taskId, item.version, item.target],
            revision: item.revision,
            phase: item.phase.split(':').first,
            receipt: item.receipt,
          );
        }
      case 'workflow':
        final item = await WorkflowEffects(db).inspect(id);
        if (item != null) {
          return view(item.state, [item.runId, item.slot, item.target], revision: item.revision, receipt: item.receipt);
        }
      case 'usage':
        if ((await db.query('SELECT id FROM usage_events WHERE id=?', [id])).isNotEmpty) {
          final reading = await _usage.reading(id);
          return {
            'owner': owner,
            'id': id,
            'state': reading == null ? 'missing_reading' : 'recorded',
            'conflict': false,
            'proof': 'metering_only',
          };
        }
      case 'provider':
        final item = await _history.inspectProvider(id);
        if (item != null) return view(item.state, [item.target], receipt: item.receipt);
      case 'channel':
        final item = await ChannelClaims(db).inspect(id);
        if (item != null) return view(item.phase, [item.target], revision: item.revision, receipt: item.receipt);
      case 'import':
        for (final item in await _imports.pending()) {
          if (item.id == id) return view(item.phase, [item.digest], revision: item.revision);
        }
      case 'review':
        final row = (await db.query(
          'SELECT status,kind,principal,expected_revision,witness FROM review_operations WHERE id=?',
          [id],
        )).singleOrNull;
        if (row != null) {
          return view(
            row['status']! as String,
            [row['principal'], row['witness']],
            revision: row['expected_revision']! as int,
            phase: row['kind'] as String,
          );
        }
      case 'attachment':
        final row = (await db.query('SELECT stage,removal_id FROM attachment_files WHERE id=?', [id])).singleOrNull;
        if (row != null) return view(row['stage']! as String, [id, row['removal_id']]);
    }
    return {'state': 'no_match'};
  }

  /// Bind a protected submission to the original coordinates. No branch invokes a sender.
  Future<String> resolve(Map<String, dynamic> submission) async {
    final expected = submission['expected'] as Map<String, dynamic>;
    final owner = expected['owner'] as String;
    final id = expected['id'] as String;
    final action = submission['action'] as String;
    final receipt = submission['receipt'] as String?;
    final excluded = submission['excludedLateCompletion'] == true;
    final result = submission['result'] as Map<String, dynamic>?;
    final negative = action == 'no-effect';
    final verify = action == 'verify';
    if (receipt?.trim().isEmpty == true ||
        excluded != negative ||
        result != null && (owner != 'workflow' || action != 'confirm') ||
        receipt != null && (action != 'confirm' && !(negative && owner == 'workflow')) ||
        !const {'confirm', 'hold', 'no-effect', 'verify', 'resume'}.contains(action)) {
      throw StateError('Inconclusive evidence');
    }
    final current = await inspect('$owner:$id');
    final revision = expected['revision'] as int?;
    final state = expected['state'];
    if (current['target'] == null || current['target'] != expected['target'] || current['phase'] != expected['phase']) {
      throw StateError('Stale operation');
    }
    if (owner == 'import') {
      if ((!verify && !negative) || revision == null || state is! String) throw StateError('Domain proof required');
      final imports = _imports;
      try {
        final item = (await imports.pending()).singleWhere((item) => item.id == id);
        final original = (id: id, digest: item.digest, phase: state, revision: revision);
        if (!await imports.resolve(
          original,
          offlineNoEffect: negative,
          excludedLateCompletion: negative,
          acceptRecorded: true,
        )) {
          throw StateError('Missing proof');
        }
      } finally {
        await imports.corpus.close();
      }
      return (await inspect('import:$id'))['state']! as String;
    }
    if (owner == 'review' || owner == 'attachment') {
      if (!verify || current['revision'] != revision) throw StateError('Domain proof required');
      switch ((owner, state, current['state'])) {
        case ('review', 'pending', 'committed' || 'rolled_back'):
        case ('attachment', 'writing', 'ready' || 'retired'):
        case ('attachment', 'removing', 'removed'):
          return current['state']! as String;
        case ('review', 'pending', 'pending'):
          return _verifyReview(id);
        case ('attachment', 'writing', 'writing'):
        case ('attachment', 'removing', 'removing'):
          await PostgresAttachments(db as PostgresBackend).reconcile(operationId: id);
        default:
          throw StateError('Stale operation');
      }
      final checked = await inspect('$owner:$id');
      if (checked['conflict'] != false) throw StateError('Missing proof');
      return checked['state']! as String;
    }
    final previous = owner == 'provider' || owner == 'channel' ? revision : (revision ?? 0) + 1;
    final settledTask = owner == 'task' && current['state'] == 'settled' && current['revision'] == (revision ?? 0) + 2;
    final repeated =
        state == 'uncertain' &&
        (settledTask ||
            current['revision'] == previous &&
                (negative
                    ? const {'unsent', 'resumable', 'ready'}.contains(current['state'])
                    : current['state'] == 'confirmed'));
    if (!repeated && (current['state'] != state || current['revision'] != revision)) {
      throw StateError('Stale operation');
    }
    final writer = db as PostgresBackend;
    if (action == 'hold' || action == 'resume') {
      if (owner == 'schedule') {
        final fires = ScheduleFires(db);
        final fire = (await fires.inspect(id))!;
        if (action == 'resume') {
          await fires.resume(fire);
        } else if (!await fires.hold(fire)) {
          throw StateError('Stale schedule');
        }
      } else if (owner == 'workflow' && action == 'hold') {
        final effects = WorkflowEffects(db);
        if (!await effects.hold((await effects.inspect(id))!)) throw StateError('Stale workflow');
      } else {
        throw StateError('Unsupported action');
      }
    } else {
      if (state != 'uncertain' || verify || (!negative && receipt == null)) {
        throw StateError('Unresolved effect required');
      }
      switch (owner) {
        case 'schedule':
          final fires = ScheduleFires(db);
          final item = (await fires.inspect(id))!;
          await fires.resolve(
            (
              id: id,
              jobId: item.jobId,
              definition: item.definition,
              destination: item.destination,
              phase: item.phase,
              state: 'uncertain',
              revision: revision!,
              receipt: null,
            ),
            operationId: id,
            destination: item.destination,
            receipt: receipt,
            noEffect: negative,
            excludedLateCompletion: excluded,
          );
        case 'channel':
          final claims = ChannelClaims(db);
          final item = (await claims.inspect(id))!;
          await claims.resolve(
            (id: id, target: item.target, phase: 'uncertain', revision: revision!, receipt: null),
            receipt: receipt,
            noEffect: negative,
            excludedLateCompletion: excluded,
          );
        case 'provider':
          final item = (await _history.inspectProvider(id))!;
          await _history.resolveProvider(
            (id: id, target: item.target, state: 'uncertain', receipt: null),
            operationId: id,
            target: item.target,
            receipt: receipt,
            noEffect: negative,
            excludedLateCompletion: excluded,
          );
        case 'workflow':
          final effects = WorkflowEffects(db);
          final item = (await effects.inspect(id))!;
          await effects.resolve(
            (
              id: id,
              runId: item.runId,
              slot: item.slot,
              target: item.target,
              state: 'uncertain',
              revision: revision!,
              receipt: null,
            ),
            operationId: id,
            target: item.target,
            receipt: receipt!,
            result: result,
            excludedLateCompletion: excluded,
          );
        case 'task':
          final effects = TaskEffects.offline(writer);
          final item = (await effects.inspect(id))!;
          await effects.resolve(
            (
              id: id,
              taskId: item.taskId,
              version: item.version,
              phase: item.phase,
              target: item.target,
              state: 'uncertain',
              revision: revision!,
              receipt: null,
            ),
            operationId: id,
            target: item.target,
            receipt: receipt,
            excludedLateCompletion: excluded,
          );
        default:
          throw StateError('Unknown owner');
      }
    }
    return (await inspect('$owner:$id'))['state']! as String;
  }

  /// The owner drops a settled record whose conversation is gone, so its answer is the only outcome left to report.
  Future<String> _verifyReview(String id) async {
    final item = (await _history.unresolvedReviews()).singleWhere((item) => item['id'] == id);
    final principal = item['principal']!;
    final directory = principal == 'owner'
        ? config.workspaceDir
        : config.agent.definitions
              .map((d) => d.workspace)
              .nonNulls
              .singleWhere((w) => w.storagePrincipal == principal)
              .directory;
    final corpus = MemoryCorpusService(workspaceDir: directory);
    try {
      final committed = await _history.resolveReview(corpus, id, item['witness']! as String);
      if (committed == null) throw StateError('Missing proof');
      return committed ? 'committed' : 'rolled_back';
    } finally {
      await corpus.close();
    }
  }

  /// Refuse a partial copy before startup can scaffold a missing workspace.
  Future<Map<String, Object?>> inventory() async {
    final root = Directory(config.server.dataDir);
    final stores = PostgresInstallation(root);
    final report = <String, Object?>{'Installation': 'verified'};
    try {
      final count = await PostgresAttachments.verifyRestore(db, stores);
      report['Attachments'] = 'verified ($count)';
    } on Object {
      report['Attachments'] = 'attachment_unverified';
    }
    try {
      final policy = ManagedMemoryPolicy(config);
      final managed = [for (final entry in config.agent.definitions.where(policy.allowsCorpus)) ?entry.workspace];
      WorkspaceService(dataDir: root.path).validateManagedAgents(managed);
      final workspaces = {
        'owner': config.workspaceDir,
        for (final home in managed) home.storagePrincipal: home.directory,
      };
      final required = await db.query('SELECT DISTINCT principal,collection_id FROM review_operations');
      for (final entry in workspaces.entries) {
        final corpus = MemoryCorpusService(workspaceDir: entry.value);
        try {
          final status = await corpus.inspectRestore();
          if (required
              .where((row) => row['principal'] == entry.key)
              .any((row) => !corpus.matchesReviewCollection(row['collection_id']! as String))) {
            throw StateError('Unverified workspace');
          }
          report['Workspace ${entry.key}'] =
              'revision ${status.collectionRevision}; fingerprint=${status.collectionFingerprint}';
        } finally {
          await corpus.close();
        }
      }
      if (required.any((row) => !workspaces.containsKey(row['principal']))) throw StateError('Unverified workspace');
    } on Object {
      report['Workspace'] = 'workspace_unverified';
    }
    return {...report, ...await status()};
  }

  /// Only the serving owner can report on every workspace, the conversations and live vector coverage.
  Future<Map<String, Object?>> status({MemoryStatusService? memory}) async {
    final summary = await _usage.dailySummary();
    final pending = await _imports.pending();
    final index = await _index();
    final owner = memory?.retrievalCurrent;
    final covered = owner == null ? (config.search.backend == 'hybrid' ? null : true) : await owner();
    final retrieval = switch (covered) {
      null => 'unavailable',
      true when index == 'healthy' => 'current',
      _ => 'incomplete',
    };
    return {
      'Sessions': (await db.query('SELECT count(*) AS total FROM sessions')).single['total'],
      'Budget': summary?['token_usage_complete'] == false ? 'incomplete' : 'current',
      'Index': index,
      'Retrieval': retrieval,
      'Import': pending.isEmpty ? 'clear' : 'pending',
      'Outstanding': [...await _outstanding(), for (final item in pending) 'import:${item.id}'],
    };
  }

  Future<String> _index() async {
    try {
      final status = MemoryCorpusService.readPersistedStatus(workspaceDir: config.workspaceDir);
      if (status == null) return 'unknown';
      final health = await IndexHealthStore(workspaceDir: config.workspaceDir)
          .read(canonicalRevision: status.collectionRevision, canonicalFingerprint: status.collectionFingerprint);
      return health.state.name;
    } on Object {
      return 'unknown';
    }
  }

  /// The ID travels only in the authenticated request body.
  Future<Response> handle(Request request, MemoryStatusService? memory) async {
    if (!requestHasAdminAccess(request)) return errorResponse(403, 'FORBIDDEN', 'Administrator required');
    final body = await readJsonObject(request);
    if (body.error != null) return body.error!;
    try {
      final id = body.value!['operation'];
      if (id != null && (id is! String || !id.contains(':'))) {
        return errorResponse(400, 'INVALID_INPUT', 'Expected owner:id');
      }
      return jsonResponse(200, id is String ? await inspect(id) : await status(memory: memory));
    } on Object {
      return errorResponse(503, 'UNAVAILABLE', 'Operator details unavailable');
    }
  }
}
