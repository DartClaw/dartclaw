import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:uuid/uuid.dart';

/// One dispatch boundary. Only fingerprints and operation identities may cross the operator boundary.
typedef ScheduleFire = ({
  String id,
  String jobId,
  String definition,
  String destination,
  String phase,
  String state,
  int revision,
  String? receipt,
});

/// Receipts for scheduler effects. Prompt history alone cannot certify a delivery (ADR-074).
final class ScheduleFires(final DatabaseBackend _db) {
  static const _columns = 'id,job_id,definition,destination,phase,state,revision,execution_receipt,delivery_receipt';

  /// A committed claim may have escaped the host even when no receiver has replied yet.
  Future<void> reconcile() async {
    await _db.execute("UPDATE schedule_fires SET state='uncertain', revision=revision+1 WHERE state='claimed'");
  }

  /// Eligible queued work retains its identity when a writer is replaced.
  Future<String?> enqueue({
    required String jobId,
    required String definition,
    required String destination,
    required String sessionKey,
    required bool once,
  }) => _db.transaction((tx) async {
    final prior = (await tx.query(
      "SELECT id,definition,state FROM schedule_fires WHERE job_id=? AND state <> 'confirmed'",
      [jobId],
    )).firstOrNull;
    if (prior != null) {
      return prior['state'] == 'queued' && prior['definition'] == definition ? prior['id']! as String : null;
    }
    final id = const Uuid().v4();
    final count = await tx.execute(
      """INSERT INTO schedule_fires (id,job_id,definition,destination,session_key,one_shot,phase,state,revision)
        VALUES (?,?,?,?,?,?,'execution','queued',0) ON CONFLICT DO NOTHING""",
      [id, jobId, definition, destination, sessionKey, once ? definition : null],
    );
    return count == 1 ? id : null;
  });

  /// Returns a saved result only when dispatching a queued delivery.
  Future<String?> claim(String id, String phase, {String? sessionKey}) => _db.transaction((tx) async {
    final row = (await tx.query(
      """UPDATE schedule_fires SET state='claimed',revision=revision+1,session_key=COALESCE(?,session_key)
         WHERE id=? AND phase=? AND state=? RETURNING pending_result""",
      [sessionKey, id, phase, 'queued'],
    )).single;
    return row['pending_result'] as String?;
  });

  /// Saves execution independently so a lost delivery reply can never repeat the provider turn.
  Future<void> executed(String id, String receipt, {String? deliver}) => _db.transaction((tx) async {
    final changed = await tx.execute(
      """
        UPDATE schedule_fires SET execution_receipt=?, phase=?, state=?, pending_result=?, revision=revision+1
        WHERE id=? AND phase='execution' AND state='claimed'""",
      [receipt, deliver == null ? 'execution' : 'delivery', deliver == null ? 'confirmed' : 'queued', deliver, id],
    );
    if (changed != 1) throw StateError('Stale schedule execution');
  });

  /// Settles a fire that never reached a provider: nothing to run, or refused before its claim.
  Future<void> settleUnsent(String id, String receipt) async {
    await _db.execute(
      "UPDATE schedule_fires SET state='confirmed', execution_receipt=?,revision=revision+1 WHERE id=? AND state='queued'",
      [receipt, id],
    );
  }

  /// The [delivered] counterpart receipt for a send no receiver was there to take.
  static const undeliveredReceipt = 'undelivered';

  Future<void> delivered(String id) => _settleDelivery(id, id);

  /// Settles a result nobody received. Nothing left the host, so the next fire needs no operator evidence
  /// and the run's conversation keeps the result.
  Future<void> undelivered(String id) => _settleDelivery(id, undeliveredReceipt);

  Future<void> _settleDelivery(String id, String receipt) async {
    if (await _db.execute(
          """UPDATE schedule_fires SET state='confirmed',delivery_receipt=?,pending_result=NULL,revision=revision+1
      WHERE id=? AND phase='delivery' AND state='claimed'""",
          [receipt, id],
        ) !=
        1) {
      throw StateError('Stale schedule delivery');
    }
  }

  /// A retry is safe only when a receiver explicitly reports failure before acceptance.
  Future<void> retry(String id) async {
    if (await _db.execute(
          """UPDATE schedule_fires SET state='queued',revision=revision+1
      WHERE id=? AND phase='execution' AND state='claimed'""",
          [id],
        ) !=
        1) {
      throw StateError('Stale schedule retry');
    }
  }

  Future<void> interrupt(String id) async {
    await _db.execute(
      "UPDATE schedule_fires SET state='uncertain',revision=revision+1 WHERE id=? AND state='claimed'",
      [id],
    );
  }

  /// Quarantine a queued item that might have escaped after the restored snapshot.
  Future<bool> hold(ScheduleFire expected) => _db.transaction((tx) async {
    if (expected.state != 'queued' || await inspect(expected.id) != expected) return false;
    return await tx.execute(
          """UPDATE schedule_fires SET state='uncertain', revision=revision+1
      WHERE id=? AND revision=? AND state='queued'""",
          [expected.id, expected.revision],
        ) ==
        1;
  });

  /// The offline operator supplies independent evidence for this dispatch boundary.
  Future<ScheduleFire> resolve(
    ScheduleFire expected, {
    required String operationId,
    required String destination,
    String? receipt,
    bool noEffect = false,
    bool excludedLateCompletion = false,
  }) => _db.transaction((tx) async {
    if (operationId != expected.id ||
        destination != expected.destination ||
        expected.state != 'uncertain' ||
        (noEffect ? receipt != null || !excludedLateCompletion : receipt == null || receipt.trim().isEmpty)) {
      throw StateError('Inconclusive schedule evidence');
    }
    final current = await inspect(operationId);
    final state = noEffect ? 'resumable' : 'confirmed';
    if (current != expected) {
      if (current != null &&
          current.phase == expected.phase &&
          current.definition == expected.definition &&
          current.destination == destination &&
          current.revision == expected.revision + 1 &&
          current.state == state &&
          current.receipt == receipt) {
        return current;
      }
      throw StateError('Stale or conflicting schedule evidence');
    }
    final column = expected.phase == 'delivery' ? 'delivery_receipt' : 'execution_receipt';
    await tx.execute(
      '''UPDATE schedule_fires SET state=?, $column=?, revision=revision+1,
      evidence=?, pending_result=CASE WHEN ?=1 THEN pending_result END WHERE id=? AND revision=?''',
      [
        state,
        receipt,
        noEffect ? 'excluded_late_completion' : 'receipt',
        noEffect ? 1 : 0,
        operationId,
        expected.revision,
      ],
    );
    return (await inspect(operationId))!;
  });

  /// Reopens only the selected proven-safe operation. Resolving alone never calls a receiver.
  Future<void> resume(ScheduleFire expected) async {
    if (expected.state != 'resumable' ||
        await _db.execute(
              """UPDATE schedule_fires SET state='queued',revision=revision+1
      WHERE id=? AND revision=? AND state='resumable' AND definition=? AND destination=? AND phase=?""",
              [expected.id, expected.revision, expected.definition, expected.destination, expected.phase],
            ) !=
            1) {
      throw StateError('Fire is no longer resumable');
    }
  }

  Future<ScheduleFire?> inspect(String id) async =>
      (await _db.query('SELECT $_columns FROM schedule_fires WHERE id=?', [id])).map(_read).firstOrNull;

  Future<List<ScheduleFire>> outstanding() async => [
    for (final row in await _db.query("SELECT $_columns FROM schedule_fires WHERE state <> 'confirmed' ORDER BY id"))
      _read(row),
  ];

  static ScheduleFire _read(Map<String, Object?> row) => (
    id: row['id']! as String,
    jobId: row['job_id']! as String,
    definition: row['definition']! as String,
    destination: row['destination']! as String,
    phase: row['phase']! as String,
    state: row['state']! as String,
    revision: row['revision']! as int,
    receipt: row['${row['phase']}_receipt'] as String?,
  );

  /// Only the exact consumed configuration is retired on a matching restore.
  Future<bool> isSpent(String definition) async =>
      (await _db.query("SELECT 1 FROM schedule_fires WHERE one_shot=? AND state='confirmed'", [definition])).isNotEmpty;

  Future<bool> protects(String key) async => (await _db.query(
    "SELECT 1 FROM schedule_fires WHERE state <> 'confirmed' AND session_key=? LIMIT 1",
    [key],
  )).isNotEmpty;

  Future<Set<String>> protectedKeys() async => {
    for (final row in await _db.query("SELECT session_key FROM schedule_fires WHERE state <> 'confirmed'"))
      row['session_key']! as String,
  };
}
