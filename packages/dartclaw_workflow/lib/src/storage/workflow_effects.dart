import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' show PostgresBackend, PostgresInterlock;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:uuid/uuid.dart';

import '../workflow/workflow_definition.dart' show WorkflowDefinition;
import '../workflow/workflow_effect_result.dart';

/// Inspection excludes commands, prompts and result payloads.
typedef WorkflowEffect = ({
  String id,
  String runId,
  String slot,
  String target,
  String state,
  int revision,
  String? receipt,
});

/// Installation-owned dispatch. Only an unclaimed intent can be sent after restart.
final class WorkflowEffects(final DatabaseBackend _db) {
  /// Captures the same writer for executor callbacks and their checkpoint writes.
  PostgresInterlock get writer => switch (_db) {
    PostgresBackend(writer: final owner?) => owner,
    _ => throw StateError('Workflow dispatch needs the installation writer'),
  };

  static const _summary = 'id,run_id,slot,target,state,revision,receipt';

  /// Runs while the replacement owner still has intake closed.
  Future<void> reconcile() async {
    await _db.execute("UPDATE workflow_effects SET state='uncertain',revision=revision+1 WHERE state='claimed'");
  }

  static Map<String, dynamic>? _readResult(String slot, Object? encoded) {
    if (encoded is! String) return null;
    try {
      final result = jsonDecode(encoded);
      if (result is! Map<String, dynamic>) return null;
      WorkflowEffectResult.validate(slot, result);
      return result;
    } on FormatException {
      return null;
    } on StateError {
      return null;
    }
  }

  /// Quarantines an intent restored from a snapshot taken before possible delivery.
  Future<bool> hold(WorkflowEffect expected) async {
    if (expected.state != 'ready') return false;
    return await _db.execute(
          """UPDATE workflow_effects SET state='uncertain',revision=revision+1
      WHERE id=? AND run_id=? AND slot=? AND target=? AND revision=? AND state='ready'""",
          [expected.id, expected.runId, expected.slot, expected.target, expected.revision],
        ) ==
        1;
  }

  /// Reads the evidence coordinates and disposition for one operation.
  Future<WorkflowEffect?> inspect(String id) async {
    final rows = await _db.query('SELECT $_summary FROM workflow_effects WHERE id=?', [id]);
    if (rows.isEmpty) return null;
    final row = rows.single;
    return (
      id: id,
      runId: row['run_id'] as String,
      slot: row['slot'] as String,
      target: row['target'] as String,
      state: row['state'] as String,
      revision: row['revision'] as int,
      receipt: row['receipt'] as String?,
    );
  }

  /// Prevents cleanup and continuation from invalidating an outstanding claim.
  Future<void> requireSettled(String runId, {bool recovering = false}) async {
    // Older offline confirmations accepted any nonempty object. Preserve the receiver's
    // receipt and quarantine unreadable evidence before a checkpoint or cleanup can advance.
    final previous = await _db.query(
      "SELECT id,slot,result,revision FROM workflow_effects WHERE run_id=? AND state='confirmed'",
      [runId],
    );
    for (final row in previous) {
      if (_readResult(row['slot'] as String, row['result']) != null) continue;
      await _db.execute(
        """UPDATE workflow_effects SET state='uncertain',revision=revision+1
        WHERE id=? AND revision=? AND state='confirmed'""",
        [row['id'], row['revision']],
      );
      throw StateError("Workflow effect ${row['id']} needs corrected evidence");
    }
    final rows = await _db.query(
      """SELECT id FROM workflow_effects WHERE run_id=? AND (state IN ('uncertain','claimed')
         OR (?=1 AND state='ready' AND receipt IS NOT NULL)) LIMIT 1""",
      [runId, recovering ? 1 : 0],
    );
    if (rows.isNotEmpty) {
      throw StateError("Workflow effect ${rows.single['id']} requires an explicit resolution or resume");
    }
  }

  /// Lets an explicit resume or retry repeat every failed shell step, promotion and publish as a new operation.
  Future<void> reopenFailures(String runId) => _db.execute(
    """DELETE FROM workflow_effects WHERE run_id=? AND state='confirmed' AND (
         (slot LIKE 'bash:%' AND result::jsonb->'success'='false'::jsonb)
         OR (slot LIKE 'publish:%' AND result::jsonb->>'status'='failed')
         OR (slot LIKE 'promote:%' AND (result::jsonb->'files' IS NOT NULL OR result::jsonb->'error' IS NOT NULL)))""",
    [runId],
  );

  /// Forgets the settled shell steps among [stepIds] that ran for foreach item [index], which starts again.
  Future<void> discardItemShellSteps(String runId, Iterable<String> stepIds, int index) async {
    for (final stepId in stepIds) {
      // The slot ends in the step's scope object, which names its item.
      await _db.execute(
        """DELETE FROM workflow_effects WHERE run_id=? AND state='confirmed' AND starts_with(slot,?) AND slot ~ ?""",
        [runId, 'bash:$stepId:{"', '"map\\.index":$index[,}]'],
      );
    }
  }

  /// Forgets the settled promotions of foreach item [index], which the engine sends through another promotion pass.
  Future<void> discardItemPromotions(String runId, String controllerId, int index) => _db.execute(
    // Only the approved candidate follows the item. Step IDs may themselves contain ":" or LIKE wildcards.
    r"""DELETE FROM workflow_effects WHERE run_id=? AND state='confirmed' AND regexp_replace(slot,':[^:]*$','')=?""",
    [runId, 'promote:map:$controllerId:$index'],
  );

  /// A live shell step fails when a declared output is missing, so its replayed result must carry them all.
  static Future<void> _requireDeclaredOutputs(
    DatabaseBackend db,
    WorkflowEffect effect,
    Map<String, dynamic> result,
  ) async {
    if (!effect.slot.startsWith('bash:') || result['success'] != true) return;
    final row = (await db.query('SELECT definition_json FROM workflow_runs WHERE id=?', [effect.runId])).single;
    final definition = jsonDecode(row['definition_json'] as String) as Map<String, dynamic>;
    if (definition.isEmpty) return;
    final id = WorkflowEffectResult.bashStepId(effect.slot, result);
    final step = WorkflowDefinition.fromJson(definition).steps.singleWhere((step) => step.id == id);
    final outputs = result['outputs'] as Map<String, dynamic>;
    final missing = step.outputKeys.where((key) => outputs[key] == null);
    if (missing.isNotEmpty) throw StateError('Workflow result lacks declared outputs: ${missing.join(', ')}');
  }

  /// A receipt includes the outcome the executor would otherwise have returned.
  /// Negative evidence must rule out the retired dispatch completing later.
  Future<WorkflowEffect> resolve(
    WorkflowEffect expected, {
    required String operationId,
    required String target,
    required String receipt,
    Map<String, dynamic>? result,
    bool excludedLateCompletion = false,
  }) => _db.transaction((tx) async {
    if (operationId != expected.id ||
        target != expected.target ||
        expected.state != 'uncertain' ||
        receipt.trim().isEmpty ||
        (result == null) != excludedLateCompletion) {
      throw StateError('Inconclusive workflow evidence');
    }
    if (result != null) {
      WorkflowEffectResult.validate(expected.slot, result);
      await _requireDeclaredOutputs(tx, expected, result);
    }
    final state = result == null ? 'ready' : 'confirmed';
    final encoded = result == null ? null : jsonEncode(result);
    final changed = await tx.execute(
      """UPDATE workflow_effects SET state=?,receipt=?,result=?,revision=revision+1
      WHERE id=? AND run_id=? AND slot=? AND target=? AND state='uncertain' AND revision=?
        AND (result IS NULL OR (receipt=? AND ?='confirmed'))""",
      [state, receipt, encoded, operationId, expected.runId, expected.slot, target, expected.revision, receipt, state],
    );
    final saved = await inspect(operationId);
    if (changed == 0 &&
        (saved !=
                (
                  id: operationId,
                  runId: expected.runId,
                  slot: expected.slot,
                  target: target,
                  state: state,
                  revision: expected.revision + 1,
                  receipt: receipt,
                ) ||
            (await tx.query('SELECT result FROM workflow_effects WHERE id=?', [operationId])).single['result'] !=
                encoded)) {
      throw StateError('Stale or conflicting workflow evidence');
    }
    return saved!;
  });

  /// The logical slot survives a retry. A different target cannot use its receipt.
  Future<Map<String, dynamic>> dispatch(
    String runId,
    String slot,
    List<Object?> target,
    Future<Map<String, dynamic>> Function(String id) send,
  ) => writer.admit(() async {
    final digest = sha256.convert(utf8.encode(jsonEncode(target))).toString();
    final rows = await _db.query(
      """INSERT INTO workflow_effects(id,run_id,slot,target,state,revision)
      VALUES (?,?,?,?,'ready',0) ON CONFLICT(run_id,slot) DO UPDATE SET slot=excluded.slot
      RETURNING id,state,target,result,revision""",
      [const Uuid().v4(), runId, slot, digest],
    );
    final row = rows.single;
    final id = row['id'] as String;
    if (row['target'] != digest) throw StateError('Workflow effect $id has a different target');
    if (row['state'] == 'confirmed') {
      return _readResult(slot, row['result']) ?? (throw StateError('Workflow effect $id needs corrected evidence'));
    }
    final changed = await _db.transaction(
      (tx) => tx.execute(
        """UPDATE workflow_effects SET state='claimed',revision=revision+1
      WHERE id=? AND revision=? AND state='ready' AND NOT EXISTS
      (SELECT 1 FROM workflow_effects WHERE run_id=? AND state='uncertain')""",
        [id, row['revision'], runId],
      ),
    );
    if (changed != 1) throw StateError('Workflow effect $id needs reconciliation');
    try {
      writer.checkAdmission();
      final result = await send(id);
      WorkflowEffectResult.validate(slot, result);
      final saved = await _db.transaction(
        (tx) => tx.execute(
          """UPDATE workflow_effects SET state='confirmed',result=?,receipt=id,revision=revision+1
        WHERE id=? AND state='claimed'""",
          [jsonEncode(result), id],
        ),
      );
      if (saved != 1) throw StateError('Workflow effect $id lost its claim');
      return result;
    } catch (_) {
      await _db.execute(
        "UPDATE workflow_effects SET state='uncertain',revision=revision+1 WHERE id=? AND state='claimed'",
        [id],
      );
      rethrow;
    }
  });
}
