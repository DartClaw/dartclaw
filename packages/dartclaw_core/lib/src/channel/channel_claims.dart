import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'channel.dart';
import 'threaded_notifications.dart';
import '../storage/postgres_backend.dart';

/// Public recovery evidence contains no reply, channel address or authorization secret.
typedef ChannelDispatch = ({String id, String target, String phase, int revision, String? receipt});

/// Another transport already committed the original and its turn.
final class RepeatedIngress implements Exception {
  const new();
}

/// Native identities are consumed by the same transaction that installs the work (ADR-073).
final class ChannelClaims(final DatabaseBackend db) {
  static String _digest(Object input) => sha256.convert(utf8.encode(jsonEncode(input))).toString();

  static String source(ChannelMessage message) =>
      _digest([message.channelType.name, message.metadata['eventId'] ?? message.metadata['messageName'] ?? message.id]);

  // Bind resume to the staged original, never to an arbitrary transport metadata field.
  static final _held = Expando<({String evidence, List<Map<String, dynamic>> files})>();
  static List<Map<String, dynamic>>? staged(ChannelMessage message) => _held[message]?.files;

  /// Payload is erased when the original is consumed or its grant no longer matches.
  Future<bool> hold(ChannelMessage message, String grant, List<Map<String, dynamic>> files) async {
    final payload = jsonEncode({
      'arrival': DateTime.now().toUtc().toIso8601String(),
      'grant': grant,
      'id': message.id,
      'sender': message.senderJid,
      'group': message.groupJid,
      'text': message.text,
      'metadata': message.metadata,
      'timestamp': message.timestamp.toIso8601String(),
      'mentions': message.mentionedJids,
      'files': files,
    });
    final admitted =
        await db.execute(
          "INSERT INTO channel_claims (id,target,phase,receipt) VALUES (?,?,'held',?) ON CONFLICT DO NOTHING",
          [source(message), message.channelType.name, payload],
        ) ==
        1;
    if (admitted) _held[message] = (evidence: payload, files: files);
    return admitted;
  }

  /// Startup restores only messages that have not yet reached turn admission.
  Future<List<({ChannelMessage message, String grant})>> held() async {
    final result = <({ChannelMessage message, String grant})>[];
    for (final row in await db.query(
      "SELECT target,receipt FROM channel_claims WHERE phase='held' ORDER BY receipt::jsonb->>'arrival'",
    )) {
      final evidence = row['receipt']! as String;
      final data = jsonDecode(evidence) as Map<String, dynamic>;
      final message = ChannelMessage(
        id: data['id'] as String,
        channelType: ChannelType.values.byName(row['target']! as String),
        senderJid: data['sender'] as String,
        groupJid: data['group'] as String?,
        text: data['text'] as String,
        timestamp: DateTime.parse(data['timestamp'] as String),
        mentionedJids: (data['mentions'] as List).cast<String>(),
        metadata: data['metadata'] as Map<String, dynamic>,
      );
      _held[message] = (evidence: evidence, files: (data['files'] as List).cast<Map<String, dynamic>>());
      result.add((message: message, grant: data['grant'] as String));
    }
    return result;
  }

  Future<void> decline(ChannelMessage message) async {
    await db.execute("UPDATE channel_claims SET phase='refused',receipt=NULL WHERE id=? AND phase='held'", [
      source(message),
    ]);
  }

  /// Retiring the dispatching writer invalidates its outstanding continuations.
  Future<void> reconcile() async {
    await db.execute("UPDATE channel_claims SET phase='uncertain' WHERE phase='sending'");
  }

  /// Receiver evidence supplied by a void channel adapter on the active send.
  static final _sink = Object();

  /// Adapters with a void interface return the receiver ID in the scope of the claimed post.
  static void received(String? nativeId) => (Zone.current[_sink] as void Function(String?)?)?.call(nativeId);

  /// An explicit protocol refusal allows a negative outcome.
  static void rejected() => received('');

  /// Native fallback and queue retries must not repeat an ambiguous dispatch.
  static bool get tracking => Zone.current[_sink] != null;

  /// A transport which waits for its own rate limit checks the admitting writer again.
  static bool get writerCurrent => !tracking || PostgresInterlock.current?.canDispatch != false;

  /// SQL claims precede native I/O. Only a transport acknowledgement can certify a post.
  static Future<T?> send<T>(
    ChannelClaims? store,
    List<Object?> operation,
    List<Object?> route,
    bool Function() permitted,
    Future<T> Function() deliver,
  ) async {
    if (store == null) return deliver();
    final db = store.db;
    if (db is PostgresBackend && db.writer != null && PostgresInterlock.current == null) {
      return db.writer!.admit(() => send(store, operation, route, permitted, deliver));
    }
    final attempt = operation.first == 'answer' ? operation[1] : null;
    final id = _digest(['send', ...operation]);
    final target = _digest(route);
    final row = (await db.query(
      """INSERT INTO channel_claims(id,target,phase)
      SELECT ?,?,'sending' WHERE CAST(? AS TEXT) IS NULL OR EXISTS (
        SELECT 1 FROM conversation_attempts a JOIN sessions s ON s.id=a.session_id AND s.lifetime=a.lifetime
        WHERE a.turn_id=? AND a.answer_id IS NOT NULL AND a.completion_position IS NOT NULL AND s.metadata::jsonb->>'type'='channel')
      ON CONFLICT(id) DO UPDATE SET phase='sending',revision=channel_claims.revision+1
      WHERE channel_claims.phase='unsent' AND channel_claims.target=excluded.target RETURNING revision""",
      [id, target, attempt, attempt],
    )).firstOrNull;
    if (row == null) return null;
    final revision = row['revision'];
    String? receipt;
    var state = 'uncertain';
    try {
      if (PostgresInterlock.current?.canDispatch == false || !permitted()) {
        state = 'unsent';
        return null;
      }
      final outcome = await runZoned(deliver, zoneValues: {_sink: (String? nativeId) => receipt = nativeId});
      if (outcome is ThreadedPost) receipt = outcome.messageId;
      if (outcome == true && operation.first == 'edit') receipt = route.last as String;
      return receipt == null || receipt == '' ? null : outcome;
    } finally {
      if (PostgresInterlock.current?.canDispatch != false) {
        if (receipt == '') {
          state = 'rejected';
          receipt = null;
        }
        if (receipt != null) state = 'confirmed';
        await db.execute(
          """UPDATE channel_claims SET phase=?,receipt=? WHERE id=? AND target=? AND phase='sending' AND revision=?""",
          [state, receipt, id, target, revision],
        );
      }
    }
  }

  /// Returns only outbound operations still lacking independent receiver evidence.
  Future<List<ChannelDispatch>> unresolved() async => (await db.query(
    "SELECT id,target,phase,revision,receipt FROM channel_claims WHERE phase IN ('uncertain','sending')",
  )).map(_read).toList();

  /// Never expose inbound reservations or their protected messages as dispatch evidence.
  Future<ChannelDispatch?> inspect(String id) async => (await db.query(
    "SELECT id,target,phase,revision,receipt FROM channel_claims WHERE id=? AND phase IN ('uncertain','sending','confirmed','unsent')",
    [id],
  )).map(_read).singleOrNull;

  static ChannelDispatch _read(Map<String, Object?> row) => (
    id: row['id']! as String,
    target: row['target']! as String,
    phase: row['phase']! as String,
    revision: row['revision']! as int,
    receipt: row['receipt'] as String?,
  );

  /// Settlement never dispatches. A negative observation alone cannot exclude a late write.
  Future<void> resolve(
    ChannelDispatch expected, {
    String? receipt,
    bool noEffect = false,
    bool excludedLateCompletion = false,
  }) async {
    if (expected.phase != 'uncertain' ||
        (noEffect ? receipt != null || !excludedLateCompletion : receipt == null || receipt.trim().isEmpty)) {
      throw StateError('Inconclusive channel evidence');
    }
    final result = noEffect ? 'unsent' : 'confirmed';
    final count = await db.execute(
      """UPDATE channel_claims SET phase=?,receipt=? WHERE id=? AND target=? AND revision=?
      AND (phase='uncertain' OR (phase=? AND receipt IS NOT DISTINCT FROM ?))""",
      [result, receipt, expected.id, expected.target, expected.revision, result, receipt],
    );
    if (count != 1) throw StateError('Stale or conflicting channel evidence');
  }

  /// Refusal after resume is terminal for this native identity as well.
  Future<bool> consumed(ChannelMessage message) async => (await db.query(
    "SELECT 1 FROM channel_claims WHERE id=? AND (phase<>'held' OR receipt IS DISTINCT FROM ?)",
    [source(message), _held[message]?.evidence],
  )).isNotEmpty;

  /// A receipt lives beyond the transport's replay window.
  Future<String?> accepted(String id) async =>
      (await db.query("SELECT receipt FROM channel_claims WHERE id=? AND phase='admitted'", [
            id,
          ])).firstOrNull?['receipt']
          as String?;

  /// An admission links every coalesced original to this one execution.
  Future<void> admit(String id, String surface, String attempt, {ChannelMessage? original}) async {
    final written = await db.execute(
      """INSERT INTO channel_claims (id,target,phase,receipt) VALUES (?,?,'admitted',?)
         ON CONFLICT(id) DO UPDATE SET phase='admitted',receipt=excluded.receipt
         WHERE channel_claims.phase='held' AND channel_claims.target=excluded.target AND channel_claims.receipt=?""",
      [id, surface, attempt, original == null ? null : _held[original]?.evidence],
    );
    if (written != 1) throw const RepeatedIngress();
  }
}
