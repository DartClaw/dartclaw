import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

import '../channel/channel.dart';
import '../channel/channel_claims.dart';
import '../memory/memory_corpus_service.dart';
import '../search/conversation_index_projection.dart';
import '../search/postgres_fts_index.dart';
import '../search/vector_index.dart';
import 'conversation_state.dart';
import 'message_service.dart';
import 'postgres_attachments.dart';
import 'postgres_backend.dart';
import 'session_service.dart';
import 'schedule_fires.dart';
import 'stored_time.dart';

part 'postgres_findings.dart';

/// The expected request identity and target intent captured before dispatch.
typedef ConversationAdmissionRecord = ({String turnId, String submissionId, String revisionId, String intent});

/// The terminal link and the independently allocated position of a successful answer.
typedef ConversationSettlementRecord = ({
  String turnId,
  String requestId,
  bool completed,
  String? findingsScope,
  String? Function(int?) encode,
});

typedef _PendingAnswer = ({
  String sessionId,
  int lifetime,
  String answerId,
  int? position,
  ConversationSettlementRecord settlement,
});

/// Opaque evidence for one provider operation. The target binds the provider, policy and request revision.
typedef ProviderOperation = ({String id, String target, String state, String? receipt});

/// Server session and original rows sharing the admission and settlement transaction.
final class PostgresConversations {
  new(this.backend, {required this.language, this.attachments});

  final PostgresAttachments? attachments;

  final DatabaseBackend backend;
  final String language;

  /// Only a committed successful receipt proves an interrupted original completed.
  Future<Map<String, String>> settledRequests(String session, int lifetime, List<String> turns) async => {
    for (final link in await backend.query(
      "SELECT turn_id,request_id FROM conversation_attempts WHERE session_id=? AND lifetime=? AND turn_id IN (${List.filled(turns.length, '?').join(',')}) AND answer_id IS NOT NULL AND completion_position IS NOT NULL",
      [session, lifetime, ...turns],
    ))
      link['turn_id']! as String: link['request_id']! as String,
  };

  /// Commit the dispatch boundary before making the external call.
  Future<void> claimProvider(String session, String turn, String request, String target) async {
    final changed = await backend.execute(
      """INSERT INTO provider_operations(turn_id,session_id,lifetime,dispatch,target)
      SELECT turn_id,session_id,lifetime,'claimed',encode(sha256(convert_to(json_build_array(?::text,intent,revision_id)::text,'UTF8')),'hex')
      FROM conversation_attempts WHERE session_id=? AND turn_id=? AND request_id=? AND answer_id IS NULL
      AND lifetime=(SELECT lifetime FROM sessions WHERE id=?) ON CONFLICT DO NOTHING""",
      [target, session, turn, request, session],
    );
    if (changed != 1) throw StateError('Provider dispatch refused');
  }

  /// Startup under a validated owner. A missing original cannot prove non-execution.
  Future<void> reconcileProviders() async {
    await backend.execute("UPDATE provider_operations SET dispatch='uncertain' WHERE dispatch='claimed'");
  }

  /// A confirmed external effect without a local failure receipt cannot be retried.
  Future<bool> canRetryProvider(String turn, {required bool failedOrCancelled}) async {
    final operation = (await backend.query(
      '''SELECT p.dispatch,a.answer_id,a.completion_position
         FROM provider_operations p LEFT JOIN conversation_attempts a USING (turn_id,session_id,lifetime)
         WHERE p.turn_id=?''',
      [turn],
    )).singleOrNull;
    if (operation == null) return failedOrCancelled;
    return switch (operation['dispatch']) {
      'resumable' => true,
      'confirmed' => failedOrCancelled && operation['answer_id'] != null && operation['completion_position'] == null,
      _ => false,
    };
  }

  Future<ProviderOperation?> inspectProvider(String turn) async {
    final row = (await backend.query(
      'SELECT turn_id,target,dispatch,evidence FROM provider_operations WHERE turn_id=?',
      [turn],
    )).singleOrNull;
    return row == null
        ? null
        : (
            id: turn,
            target: row['target']! as String,
            state: row['dispatch']! as String,
            receipt: row['evidence'] as String?,
          );
  }

  /// Offline evidence can release a conflict but cannot start a turn or invent an answer.
  Future<ProviderOperation> resolveProvider(
    ProviderOperation expected, {
    required String operationId,
    required String target,
    String? receipt,
    bool noEffect = false,
    bool excludedLateCompletion = false,
  }) async {
    if (backend is! PostgresBackend || (backend as PostgresBackend).writer?.canDispatch != true) {
      throw StateError('Provider evidence requires the offline writer');
    }
    if (expected.id != operationId ||
        expected.target != target ||
        expected.state != 'uncertain' ||
        (noEffect ? receipt != null || !excludedLateCompletion : receipt == null || receipt.trim().isEmpty)) {
      throw StateError('Inconclusive provider evidence');
    }
    final state = noEffect ? 'resumable' : 'confirmed';
    await backend.execute(
      """UPDATE provider_operations SET dispatch=?,evidence=?
      WHERE turn_id=? AND target=? AND dispatch='uncertain' AND evidence IS NULL""",
      [state, receipt, operationId, target],
    );
    final result = await inspectProvider(operationId);
    if (result != (id: operationId, target: target, state: state, receipt: receipt)) {
      throw StateError('Stale provider evidence');
    }
    return result!;
  }

  /// The exact ordered, sealed JSON is also the journal's opaque witness.
  static String reviewWitness(Map<String, dynamic> record) =>
      sha256.convert(utf8.encode(jsonEncode(record))).toString();

  /// Return list fields only. The caller checks the current destination
  /// before counting or paging, so a missing managed workspace cannot leak a title.
  Future<List<Map<String, Object?>>> reviewHeaders(String principal) => backend.query(
    """SELECT f.session_id,f.lifetime,f.id,f.created_at,f.kind,f.header,approval.status AS decision,reversal.status AS reversal,
             approval.witness AS saved_witness,approval.expected_revision AS saved_base,
             reversal.witness AS reversed_witness,reversal.expected_revision AS reversed_base,
             (SELECT max(completion_position) FROM conversation_attempts
              WHERE session_id=f.session_id AND lifetime=f.lifetime AND findings_scope='personal') AS latest
         FROM conversation_findings f JOIN sessions s ON s.id=f.session_id AND s.lifetime=f.lifetime
         LEFT JOIN review_operations approval ON approval.review_id=f.id AND approval.kind='approval'
         LEFT JOIN review_operations reversal ON reversal.review_id=f.id AND reversal.kind='reversal'
         WHERE f.audience=? AND f.kind IN ('summaries','reviews')
         ORDER BY f.created_at DESC,f.id""",
    [principal],
  );

  /// Safe for diagnostics and offline inspection even after source retirement.
  Future<List<Map<String, Object?>>> unresolvedReviews() =>
      backend.query("""SELECT id,kind,principal,collection_id,expected_revision,witness FROM review_operations
       WHERE status='pending' ORDER BY id""");

  /// Recover the journal outside SQL before allowing mutations in this workspace.
  Future<void> bindReviews(String principal, MemoryCorpusService corpus) async {
    corpus.registerReviewGuard((witness) async {
      final held = await backend.query('SELECT witness FROM review_operations WHERE pending_principal=?', [principal]);
      if (held.isEmpty && witness != null && witness.startsWith('inbox:')) return;
      if (held.firstOrNull?['witness'] != witness) {
        throw const MemoryCorpusRecoveryRequired(
          'Check the outstanding private memory review before editing this workspace',
        );
      }
    });
    (_workspaces[backend] ??= {})[principal] = corpus;
    await _recoverReviews({principal: corpus});
  }

  static final _workspaces = Expando<Map<String, MemoryCorpusService>>();

  Future<void> _recoverReviews(Map<String, MemoryCorpusService> workspaces) async {
    for (final item in await unresolvedReviews()) {
      final corpus = workspaces[item['principal']];
      if (corpus == null || corpus.reviewInFlight) continue;
      try {
        await resolveReview(corpus, item['id'] as String, item['witness'] as String);
      } on MemoryCorpusRecoveryRequired {
        // A workspace requiring operator repair keeps its SQL hold.
      }
    }
  }

  /// The principal hold covers a different outstanding approval or reversal too.
  Future<String?> pendingReview(String principal) async =>
      (await backend.query('SELECT id FROM review_operations WHERE pending_principal=?', [
            principal,
          ])).firstOrNull?['id']
          as String?;

  /// Resolve only the original operation, without dispatching a workspace edit.
  Future<bool?> resolveReview(MemoryCorpusService corpus, String operation, String witness) async {
    final row = (await backend.query(
      """SELECT collection_id,expected_revision,status FROM review_operations WHERE id=? AND witness=?
             AND witness=encode(sha256(convert_to(protected,'UTF8')),'hex')""",
      [operation, witness],
    )).firstOrNull;
    if (row == null) return null;
    final outcome = await corpus.reviewOutcome(
      row['collection_id'] as String,
      witness,
      row['expected_revision'] as int,
    );
    if (outcome == null) return null;
    if (row['status'] == 'pending') {
      final updated = await backend.execute(
        """UPDATE review_operations SET status=?,pending_principal=NULL
         WHERE id=? AND witness=? AND status='pending'""",
        [outcome ? 'committed' : 'rolled_back', operation, witness],
      );
      if (updated == 0) return resolveReview(corpus, operation, witness);
      await backend.execute(
        """DELETE FROM review_operations o WHERE id=? AND status<>'pending' AND
         NOT EXISTS (SELECT 1 FROM conversation_findings f WHERE f.id=o.review_id)""",
        [operation],
      );
    } else if (row['status'] != (outcome ? 'committed' : 'rolled_back')) {
      return null;
    }
    return outcome;
  }

  Future<bool> create(Session session, Map<String, dynamic> route) async =>
      await backend.execute('INSERT INTO sessions (id,route_key,metadata) VALUES (?,?,?) ON CONFLICT (id) DO NOTHING', [
        session.id,
        session.channelKey,
        _metadata({...session.toJson(), ...route}),
      ]) ==
      1;

  static String _metadata(Map<String, dynamic> data) => jsonEncode({
    ...data,
    for (final field in ['createdAt', 'updatedAt'])
      field: DateTime.parse(data[field] as String).toUtc().toIso8601String(),
  });

  Future<void> rotate(
    Session expected,
    Session successor,
    Map<String, dynamic> Function(Map<String, dynamic>) archive, {
    required Map<String, dynamic> route,
  }) => backend.transaction((tx) async {
    final rows = await tx.query(
      'SELECT metadata,conversation_state FROM sessions WHERE id = ? AND route_key = ? FOR UPDATE',
      [expected.id, expected.channelKey],
    );
    if (rows.isEmpty) throw StateError('Session route changed during reset');
    final previous = archive(_decode(rows.single))..remove('conversationState');
    await tx.execute('UPDATE sessions SET route_key = NULL, metadata = ? WHERE id = ?', [
      _metadata(previous),
      expected.id,
    ]);
    await _archiveArtifacts(tx, expected.id);
    await tx.execute('INSERT INTO sessions (id,route_key,metadata) VALUES (?,?,?)', [
      successor.id,
      successor.channelKey,
      _metadata({...successor.toJson(), ...route}),
    ]);
  });

  Future<void> removeKeyMapping(String key) async {
    await backend.execute('UPDATE sessions SET route_key = NULL WHERE route_key = ?', [key]);
  }

  Future<bool> exists(String id) async =>
      (await backend.query('SELECT id FROM sessions WHERE id = ?', [id])).isNotEmpty;

  Future<List<({Session session, ConversationInboxSummary summary, int? cursor})>> headers() async => [
    for (final row in await backend.query('SELECT metadata,inbox,last_cursor FROM sessions'))
      (session: Session.fromJson(_decode(row)), summary: _summary(row), cursor: row['last_cursor']! as int),
  ];

  static ConversationInboxSummary _summary(Map<String, Object?> row) => switch (row['inbox']) {
    final String inbox => ConversationInboxSummary.fromJson(jsonDecode(inbox) as Map<String, dynamic>),
    _ => ConversationState().inboxSummary,
  };

  /// The active route keys that end in the native [threadId].
  Future<List<String>> threadKeys(String threadId) async {
    final suffix = ':thread:${Uri.encodeComponent(threadId)}';
    final rows = await backend.query('SELECT route_key FROM sessions WHERE right(route_key, ?) = ?', [
      suffix.length,
      suffix,
    ]);
    return [for (final row in rows) row['route_key']! as String];
  }

  Future<Session?> byKey(String key) async {
    final row = (await backend.query('SELECT id,metadata FROM sessions WHERE route_key = ?', [key])).firstOrNull;
    if (row == null) return null;
    final session = Session.fromJson(_decode(row));
    if (session.id != row['id']) throw const FormatException('Active route conflicts with its session identity');
    return session;
  }

  Future<List<Session>> list() async => [
    for (final row in await backend.query('SELECT metadata FROM sessions')) Session.fromJson(_decode(row)),
  ];

  static Map<String, dynamic> _decode(Map<String, Object?> row) => {
    ...jsonDecode(row['metadata']! as String) as Map<String, dynamic>,
    if (row['conversation_state'] case final String state)
      'conversationState': {
        ...jsonDecode(state) as Map<String, dynamic>,
        'submissions': [
          if (row['claims'] case final String claims)
            for (final item in jsonDecode(claims) as List) jsonDecode(item as String),
        ],
        'records': [
          if (row['records'] case final String records)
            for (final item in jsonDecode(records) as List) jsonDecode(item as String),
        ],
      },
  };

  Future<Session?> session(String id) async {
    final row = (await backend.query('SELECT metadata FROM sessions WHERE id = ?', [id])).firstOrNull;
    return row == null ? null : Session.fromJson(_decode(row));
  }

  static String _claims(String projection) =>
      '''(SELECT json_agg($projection ORDER BY m.cursor)::text FROM conversation_work w
     JOIN messages m ON (w.session_id,w.lifetime,w.request_id)=(m.session_id,m.lifetime,m.id)
     WHERE w.session_id=sessions.id AND w.lifetime=sessions.lifetime)''';

  static final _allClaims = _claims('w.claim');

  // PostgreSQL decodes every field here, and refuses a NUL or the lone surrogate Dart encodes for a truncated emoji.
  static final _outcomes = _claims(r'''(SELECT row_to_json(outcome)::text
     FROM json_to_record(regexp_replace(w.claim,'\\u(d[89a-f][0-9a-f]{2}|0000)','\\ufffd','g')::json) AS outcome(
       "submissionId" text,"attemptId" text,"messageId" text,"workState" text,detail text,"updatedAt" text))''');

  // Index only the work needed for dispatch in the session revision.
  // Read each body by primary key in the stored request order.
  // A selected claim sorts last (null position) so it never displaces the inbox head on an equal timestamp.
  static String _dispatchClaims(String? selected) =>
      '''(SELECT json_agg((
      SELECT claim FROM conversation_work WHERE session_id=sessions.id
        AND lifetime=sessions.lifetime AND submission_id=live.id
    ) ORDER BY live.position)::text
    FROM (
      SELECT id,position FROM jsonb_array_elements_text(conversation_state::jsonb->'dispatchIds')
        WITH ORDINALITY ids(id,position)
      ${selected == null ? '' : '''UNION ALL SELECT submission_id,NULL FROM conversation_work
        WHERE session_id=sessions.id AND lifetime=sessions.lifetime AND submission_id=($selected)
          AND NOT conversation_state::jsonb->'dispatchIds' @> to_jsonb(submission_id)'''}
    ) live)''';

  static const _pendingApproval = "kind='approval' AND state='pending'";

  /// Selects every display record when [named] is null, else that many by primary key and any [pendingApprovals].
  static String _records(int? named, {bool pendingApprovals = false}) {
    final selected = [
      if (named != null && named > 0) 'id IN (${List.filled(named, '?').join(',')})',
      if (pendingApprovals) _pendingApproval,
    ].join(' OR ');
    if (named != null && selected.isEmpty) return 'NULL';
    return '''(SELECT json_agg(record ORDER BY position)::text FROM conversation_records
     WHERE session_id=sessions.id AND lifetime=sessions.lifetime
     ${named == null ? '' : 'AND ($selected)'})''';
  }

  static const _turnSubmission = '''SELECT submission_id FROM conversation_attempts
    WHERE turn_id=? AND session_id=sessions.id AND lifetime=sessions.lifetime''';

  static const _messageSubmission = '''SELECT metadata::jsonb->>'submissionId' FROM messages
    WHERE session_id=sessions.id AND lifetime=sessions.lifetime AND id=?''';

  static String _stateColumns(bool dispatchOnly, {String? selected}) {
    final claims = dispatchOnly
        ? "CASE WHEN conversation_state::jsonb->'dispatchIds' IS NULL THEN $_allClaims "
              'ELSE ${_dispatchClaims(selected)} END'
        : _allClaims;
    return _viewColumns(claims);
  }

  static String _viewColumns(String claims) => 'metadata,conversation_state,lifetime,$claims AS claims';

  /// Reads the display records and every request outcome, leaving the request bodies in storage.
  Future<ConversationAttentionView?> attention(String id) async {
    final row = (await backend.query(
      'SELECT ${_viewColumns(_outcomes)},${_records(null)} AS records,inbox FROM sessions WHERE id = ?',
      [id],
    )).firstOrNull;
    if (row == null) return null;
    final json = _decode(row)['conversationState'] as Map<String, dynamic>? ?? const {};
    final state = ConversationState.fromJson({...json, 'submissions': const <dynamic>[]});
    return ConversationAttentionView(
      summary: _summary(row),
      records: state.records,
      submissions: [
        for (final item in (json['submissions'] as List<dynamic>? ?? const []).cast<Map<String, dynamic>>())
          (
            submissionId: item['submissionId'] as String,
            attemptId: item['attemptId'] as String?,
            messageId: item['messageId'] as String,
            workState: ConversationWorkState.values.byName(item['workState'] as String),
            detail: item['detail'] as String?,
            updatedAt: DateTime.parse(item['updatedAt'] as String),
          ),
      ],
    );
  }

  /// A dispatch view also carries the claim of [turnId] or [messageId], which may have settled long ago.
  /// Null [recordIds] reads every display record.
  Future<Map<String, dynamic>?> read(
    String id, {
    bool dispatchOnly = false,
    String? turnId,
    String? messageId,
    Iterable<String>? recordIds,
    bool pendingApprovals = false,
  }) async {
    assert(turnId == null || messageId == null);
    final selected = turnId != null
        ? _turnSubmission
        : messageId != null
        ? _messageSubmission
        : null;
    final row = (await backend.query(
      'SELECT ${_stateColumns(dispatchOnly, selected: selected)},'
      '${_records(recordIds?.length, pendingApprovals: pendingApprovals)} AS records '
      'FROM sessions WHERE id = ?',
      [?turnId, ?messageId, ...?recordIds, id],
    )).firstOrNull;
    return row == null ? null : _decode(row);
  }

  Future<T?> mutate<T>(
    String id,
    FutureOr<T?> Function(Map<String, dynamic> json) action, {
    bool retire = false,
    bool metadataOnly = false,
    bool dispatchOnly = false,
    String? expectedRoute,
    ({ConversationSubmissionClaim claim, String metadata})? original,
    Iterable<ConversationDisplayRecord> records = const [],
  }) => backend.transaction(
    (tx) => _mutate(
      tx,
      id,
      action,
      retire: retire,
      metadataOnly: metadataOnly,
      dispatchOnly: dispatchOnly,
      expectedRoute: expectedRoute,
      original: original,
      records: records,
    ),
  );

  Future<T?> _mutate<T>(
    DatabaseBackend tx,
    String id,
    FutureOr<T?> Function(Map<String, dynamic> json) action, {
    bool retire = false,
    bool metadataOnly = false,
    bool dispatchOnly = false,
    String? expectedRoute,
    ({ConversationSubmissionClaim claim, String metadata})? original,
    Iterable<ConversationDisplayRecord> records = const [],
  }) async {
    final row = (await tx.query(
      metadataOnly
          ? 'SELECT metadata,route_key FROM sessions WHERE id = ? FOR UPDATE'
          : 'SELECT ${_stateColumns(dispatchOnly)} FROM sessions WHERE id = ? FOR UPDATE',
      [id],
    )).firstOrNull;
    if (row == null) return null;
    if (expectedRoute != null && row['route_key'] != expectedRoute) {
      throw StateError('Session route changed during key resolution');
    }
    final data = _decode(row);
    final previous = data['conversationState'] as Map<String, dynamic>?;
    final result = await action(data);
    final state = data.remove('conversationState') as Map<String, dynamic>?;
    if (state != null && !identical(state, previous)) {
      final snapshot = ConversationState.fromJson(state);
      final lifetime = row['lifetime']! as int;
      if (snapshot.lifetime != lifetime + (retire ? 1 : 0)) throw StateError('Conversation lifetime changed');
      if (!retire) {
        final old = previous == null ? ConversationState() : ConversationState.fromJson(previous);
        if (dispatchOnly && original != null) throw StateError('Admission requires full submission history');
        if (dispatchOnly && old.submissions.any((item) => snapshot.findSubmission(item.submissionId) == null)) {
          throw ConversationRevisionMismatch(snapshot.revision, old.revision);
        }
        if (original != null) {
          final claim = original.claim;
          final wire = original.metadata;
          final prior = old.findSubmission(claim.submissionId);
          if (prior == null) {
            if (claim.replacesRevisionId != null) throw StateError('Queue item disappeared');
            await _append(
              tx,
              sessionId: id,
              messageId: claim.messageId,
              role: 'user',
              content: claim.message,
              metadata: wire,
              createdAt: claim.createdAt,
              expectedLifetime: lifetime,
            );
          } else {
            if (prior.revisionId != claim.replacesRevisionId ||
                !prior.isQueueItem ||
                prior.turnId != null ||
                prior.messageId != claim.messageId) {
              throw StateError('Conversation request already claimed');
            }
            final updated = await _replace(tx, id, claim.messageId, claim.message, wire, expectedLifetime: lifetime);
            await attachments?.accept(tx, updated, lifetime, replacing: true);
          }
        }
        for (final item in snapshot.submissions) {
          final prior = old.findSubmission(item.submissionId);
          if (dispatchOnly && prior == null) {
            // A chained queue release can still carry the previous inbox head.
            if (item.workState.isTerminal) continue;
            throw StateError('Dispatch no longer owns this submission');
          }
          final payload = jsonEncode(item.toJson());
          if (prior != null && payload == jsonEncode(prior.toJson())) continue;
          await tx.execute(
            '''INSERT INTO conversation_work (session_id,lifetime,submission_id,request_id,claim)
             VALUES (?,?,?,?,?) ON CONFLICT(session_id,lifetime,submission_id) DO UPDATE SET claim=excluded.claim''',
            [id, lifetime, item.submissionId, item.messageId, payload],
          );
          final wasPending = prior?.isQueueItem == true && prior?.turnId == null;
          final pending = item.isQueueItem && item.turnId == null;
          if (attachments != null && (wasPending != pending || pending && prior?.revisionId != item.revisionId)) {
            if (wasPending) {
              await PostgresAttachments.releasePending(tx, id, lifetime, item.submissionId);
            }
            if (pending) {
              for (final file in item.attachments.map((file) => file.id).toSet()) {
                await PostgresAttachments.hold(tx, id, lifetime, file, item.submissionId);
              }
            }
          }
          final turn = item.turnId;
          if (turn == null || item.workState != ConversationWorkState.running || prior?.turnId == turn) continue;
          await _admit(tx, id, lifetime, item.messageId, (
            turnId: turn,
            submissionId: item.submissionId,
            revisionId: item.revisionId,
            intent: item.payloadDigest,
          ));
        }
        for (final record in records) {
          await tx.execute(
            '''INSERT INTO conversation_records (session_id,lifetime,id,position,kind,state,record)
             VALUES (?,?,?,(SELECT coalesce(max(position),0)+1 FROM conversation_records WHERE session_id=? AND lifetime=?),
               ?,?,?)
             ON CONFLICT(session_id,lifetime,id) DO UPDATE
             SET kind=excluded.kind,state=excluded.state,record=excluded.record''',
            [id, lifetime, record.id, id, lifetime, record.kind.name, record.state.name, jsonEncode(record.toJson())],
          );
        }
      }
      if (retire) await _retire(tx, Session.fromJson(_decode(row)), lifetime);
      state
        ..remove('submissions')
        ..remove('records')
        ..['dispatchIds'] = snapshot.dispatchIds;
      // The snapshot rarely holds every record, so the table decides whether an approval is waiting.
      await tx.execute(
        '''UPDATE sessions SET conversation_state=?, lifetime=?${retire ? ',last_cursor=0' : ''},
           inbox=(?::text::jsonb || jsonb_build_object('waiting',EXISTS(SELECT 1 FROM conversation_records
             WHERE session_id=sessions.id AND lifetime=? AND $_pendingApproval)))::text
           WHERE id=?''',
        [jsonEncode(state), snapshot.lifetime, jsonEncode(snapshot.inboxSummary.toJson()), snapshot.lifetime, id],
      );
    }
    final next = _metadata(data);
    if (next != row['metadata']) {
      if (data['type'] == SessionType.archive.name) {
        await tx.execute('UPDATE sessions SET metadata = ?, route_key = NULL WHERE id = ?', [next, id]);
        // Renaming an archive must not retire an approval made after it was archived.
        if (_decode(row)['type'] != SessionType.archive.name) await _archiveArtifacts(tx, id);
      } else {
        await tx.execute('UPDATE sessions SET metadata = ? WHERE id = ?', [next, id]);
      }
    }
    return result;
  }

  /// Installs the selected exchange membership, projections, links and edited work before dispatch.
  Future<void> branch({
    required Session destination,
    required ConversationBranchLink link,
    required ConversationState source,
    required ConversationState child,
    required List<Message> copies,
    required Set<String> files,
    required String? editedMetadata,
  }) => backend.transaction((tx) async {
    final id = destination.id;
    final attached = await _mutate(tx, link.sourceSessionId, (data) {
      final latest = ConversationState.fromJson(data['conversationState'] as Map<String, dynamic>);
      if (latest.revision != source.revision ||
          latest.lifetime != source.lifetime ||
          latest.clearing ||
          data['type'] == SessionType.archive.name) {
        throw ConversationRevisionMismatch(source.revision, latest.revision);
      }
      data['conversationState'] = latest.putBranch(link).toJson();
      return true;
    });
    if (attached != true) throw StateError('Branch source disappeared');
    await tx.execute('INSERT INTO sessions (id,metadata) VALUES (?,?)', [id, _metadata(destination.toJson())]);
    if (files.isNotEmpty) await PostgresAttachments.shareWithin(tx, link.sourceSessionId, id, files);
    for (final item in copies) {
      await _append(
        tx,
        sessionId: id,
        messageId: item.id,
        role: item.role,
        content: item.content,
        metadata: item.metadata,
        createdAt: item.createdAt,
        expectedLifetime: 0,
      );
      if (item.role == 'assistant') {
        final count = await tx.execute(
          '''INSERT INTO conversation_attempts
        (turn_id,session_id,lifetime,request_id,submission_id,revision_id,intent,answer_id,completion_position,findings_scope)
        SELECT turn_id,?,0,request_id,submission_id,revision_id,intent,answer_id,completion_position,findings_scope
        FROM conversation_attempts WHERE session_id=? AND lifetime=? AND answer_id=? AND completion_position IS NOT NULL''',
          [id, link.sourceSessionId, source.lifetime, item.id],
        );
        if (count != 1) throw StateError('Missing source settlement');
      }
    }
    await _mutate(tx, id, (data) {
      data['conversationState'] = child.putBranch(link).toJson();
      return true;
    }, original: editedMetadata == null ? null : (claim: child.submissions.single, metadata: editedMetadata));
  });

  /// An archived session answers only a caller that asks for one with [archived].
  Future<T?> artifact<T>(
    String id,
    int lifetime,
    String kind,
    Future<T> Function(Map<String, dynamic>) change, {
    String? selectedId,
    bool archived = false,
  }) => withStorageTransaction(backend, (tx) async {
    final current = await tx.query('SELECT metadata FROM sessions WHERE id = ? AND lifetime = ? FOR UPDATE', [
      id,
      lifetime,
    ]);
    if (current.isEmpty) return null;
    final session = Session.fromJson(_decode(current.single));
    if ((session.type == SessionType.archive) != archived) return null;
    final rows = await tx.query(
      'SELECT payload FROM conversation_artifacts WHERE session_id=? AND lifetime=? AND kind=?',
      [id, lifetime, kind],
    );
    final previous = rows.firstOrNull?['payload'] as String?;
    final data = <String, dynamic>{if (previous != null) kind: jsonDecode(previous)};
    final findings = kind == ConversationArtifact.conversationFindings.name
        ? _FindingsRows(tx, id, lifetime, SessionService.persistedPrincipal(session))
        : null;
    final header = findings == null ? null : await findings.load(detail: selectedId);
    if (header != null) data[kind] = {...?data[kind] as Map<String, dynamic>?, ...header};
    final previousStore = data[kind];
    final result = await change(data);
    if (findings != null) {
      if (identical(previousStore, data[kind])) return result;
      await findings.save(header!, data[kind] as Map<String, dynamic>);
    }
    final next = data[kind] == null ? null : jsonEncode(data[kind]);

    if (next != previous) {
      if (next == null) {
        await tx.execute('DELETE FROM conversation_artifacts WHERE session_id=? AND lifetime=? AND kind=?', [
          id,
          lifetime,
          kind,
        ]);
      } else {
        await tx.execute(
          'INSERT INTO conversation_artifacts (session_id,lifetime,kind,payload) VALUES(?,?,?,?) ON CONFLICT (session_id,lifetime,kind) DO UPDATE SET payload=EXCLUDED.payload',
          [id, lifetime, kind, next],
        );
      }
    }
    return result;
  });

  Future<Session?> delete(String id, {Session? expiredCron, bool Function(Session)? protected}) => backend.transaction((
    tx,
  ) async {
    final row = (await tx.query('SELECT metadata,lifetime FROM sessions WHERE id = ? FOR UPDATE', [id])).firstOrNull;
    if (row == null) return null;
    final session = Session.fromJson(_decode(row));
    if (expiredCron != null) {
      if (session.type != SessionType.cron ||
          session.channelKey != expiredCron.channelKey ||
          session.updatedAt != expiredCron.updatedAt ||
          protected!(session)) {
        return null;
      }
      if (session.channelKey case final String key?) {
        if (await ScheduleFires(tx).protects(key)) return null;
      }
    } else if (SessionService.protectedTypes.contains(session.type)) {
      throw StateError('Cannot delete ${session.type.name} session');
    }
    await _retire(tx, session, row['lifetime']! as int);
    await tx.execute('DELETE FROM sessions WHERE id = ?', [id]);
    return session;
  });

  /// Nobody has decided an unreviewed memory proposal yet, so it stays with its archived originals.
  /// Everything else about the live conversation ends here, including a settled approval's reversal data.
  static Future<void> _archiveArtifacts(DatabaseBackend tx, String id) async {
    await tx.execute(
      '''DELETE FROM conversation_findings WHERE session_id=? AND (kind<>'reviews' OR EXISTS(
           SELECT 1 FROM review_operations o WHERE o.review_id=conversation_findings.id AND o.status<>'rolled_back'))
         AND id NOT IN (SELECT f.header::jsonb->>'summary_id' FROM conversation_findings f
           WHERE f.session_id=? AND f.kind='reviews' AND f.header::jsonb->>'summary_id' IS NOT NULL
             AND NOT EXISTS(SELECT 1 FROM review_operations o WHERE o.review_id=f.id AND o.status<>'rolled_back'))''',
      [id, id],
    );
    await tx.execute("DELETE FROM review_operations WHERE session_id=? AND status<>'pending'", [id]);
    await tx.execute('DELETE FROM conversation_artifacts WHERE session_id=?', [id]);
  }

  static Future<void> _expireArtifacts(DatabaseBackend tx, String id) async {
    await tx.execute("DELETE FROM review_operations WHERE session_id=? AND status<>'pending'", [id]);
    await tx.execute('DELETE FROM conversation_findings WHERE session_id=?', [id]);
    await tx.execute('DELETE FROM conversation_artifacts WHERE session_id=?', [id]);
  }

  static Future<void> _retire(DatabaseBackend tx, Session session, int lifetime) async {
    await PostgresAttachments.retire(tx, session.id, lifetime);
    final scope = [
      SessionService.persistedPrincipal(session),
      ConversationIndexProjection.scopeId(session.id, lifetime),
    ];
    if (await PostgresVectorIndex(tx, table: VectorTable.conversationChunks).isInstalled()) {
      await tx.execute('''DELETE FROM conversation_vectors
        WHERE (user_id,document_id) IN (
          SELECT user_id,message_id FROM conversation_chunks WHERE user_id=? AND session_id=?)''', scope);
    }
    await tx.execute('DELETE FROM conversation_chunks WHERE user_id = ? AND session_id = ?', scope);
    await _expireArtifacts(tx, session.id);
    if ((await tx.query(
      "SELECT turn_id FROM provider_operations WHERE session_id=? AND lifetime=? AND dispatch='uncertain' LIMIT 1",
      [session.id, lifetime],
    )).isNotEmpty) {
      throw StateError('Unresolved provider operation');
    }
    await tx.execute(
      "DELETE FROM provider_operations WHERE session_id=? AND lifetime=? AND dispatch IN ('confirmed','resumable')",
      [session.id, lifetime],
    );
    for (final table in ['conversation_records', 'conversation_work', 'conversation_attempts', 'messages']) {
      await tx.execute('DELETE FROM $table WHERE session_id = ? AND lifetime = ?', [session.id, lifetime]);
    }
  }

  /// Only the latest admitted request per sender supplies a routing hint.
  /// The channel owner checks the current grant before opening an exchange.
  Future<Iterable<String>> recentSenders(String id, int lifetime, int count) async {
    final rows = await backend.query(
      """SELECT m.metadata::jsonb->>'senderId' AS sender
         FROM conversation_attempts a JOIN messages m USING(session_id,lifetime)
         WHERE a.session_id=? AND a.lifetime=? AND m.id=a.request_id AND a.completion_position IS NOT NULL
           AND a.findings_scope IS NOT NULL AND m.role='user' AND jsonb_typeof(m.metadata::jsonb->'senderId')='string'
         GROUP BY sender ORDER BY max(m.cursor) DESC LIMIT ?""",
      [id, lifetime, count],
    );
    return rows.map((row) => row['sender']! as String);
  }

  /// Only the completion links in this lifetime can supply originals to a findings request.
  Future<List<Message>> completedOriginals(
    String id,
    int lifetime,
    String scope, {
    required int after,
    int? through,
    bool recent = false,
    required int count,
    required int context,
  }) async {
    Future<List<Map<String, Object?>>> links(bool earlier) => backend.query(
      '''SELECT completion_position AS position,request_id,answer_id
         FROM conversation_attempts
         WHERE session_id=? AND lifetime=? AND findings_scope=? AND completion_position ${earlier ? '<=' : '>'} ?
         ${earlier || through == null ? '' : 'AND completion_position<=?'}
         ORDER BY completion_position ${earlier || recent ? 'DESC' : 'ASC'} LIMIT ?''',
      [id, lifetime, scope, after, if (!earlier) ?through, earlier ? context : count],
    );
    final positions = await links(false);
    final earlier = after == 0 ? const <Map<String, Object?>>[] : await links(true);
    final ids = {
      for (final row in earlier.followedBy(positions)) ...[row['request_id'], row['answer_id']],
    };
    if (ids.isEmpty) return const [];
    final rows = await backend.query(
      'SELECT $_columns FROM messages WHERE session_id=? AND lifetime=? AND id IN (${List.filled(ids.length, '?').join(',')})',
      [id, lifetime, ...ids],
    );
    return [for (final row in rows) Message.fromJson(row)];
  }

  /// Commits the original, its work identity and lexical entry together.
  Future<({Message message, bool inserted})> append({
    required String sessionId,
    required String messageId,
    required String role,
    required String content,
    required String? metadata,
    required DateTime createdAt,
    int? expectedLifetime,
    ConversationAdmissionRecord? admission,
    List<ChannelMessage> channelInputs = const [],
    ConversationSettlementRecord? settlement,
  }) async {
    _PendingAnswer? pending;
    final result = await backend.transaction(
      (tx) => _append(
        tx,
        sessionId: sessionId,
        messageId: messageId,
        role: role,
        content: content,
        metadata: metadata,
        createdAt: createdAt,
        expectedLifetime: expectedLifetime,
        admission: admission,
        channelInputs: channelInputs,
        settlement: settlement,
        record: (receipt) => pending = receipt,
      ),
    );
    if (pending != null) _pending[backend]?.remove(pending);
    return result;
  }

  Future<({Message message, bool inserted})> _append(
    DatabaseBackend tx, {
    required String sessionId,
    required String messageId,
    required String role,
    required String content,
    required String? metadata,
    required DateTime createdAt,
    int? expectedLifetime,
    ConversationAdmissionRecord? admission,
    List<ChannelMessage> channelInputs = const [],
    ConversationSettlementRecord? settlement,
    void Function(_PendingAnswer)? record,
  }) async {
    final locked = (await tx.query('SELECT lifetime,metadata FROM sessions WHERE id=? FOR UPDATE', [
      sessionId,
    ])).firstOrNull;
    if (locked == null) throw StateError('Missing session: $sessionId');
    final lifetime = locked['lifetime']! as int;
    if (expectedLifetime != null && lifetime != expectedLifetime) throw StateError('Conversation lifetime changed');
    final session = Session.fromJson(_decode(locked));
    if (session.type == SessionType.archive) throw StateError('Archived history is read-only');
    int? position;
    if (settlement != null) {
      final attempt = (await tx.query(
        '''SELECT answer_id,completion_position,findings_scope FROM conversation_attempts
        WHERE turn_id=? AND session_id=? AND lifetime=? AND request_id=? FOR UPDATE''',
        [settlement.turnId, sessionId, lifetime, settlement.requestId],
      )).singleOrNull;
      if (attempt == null) throw StateError('The turn no longer owns this request');
      if (attempt['answer_id'] case final String existing) {
        position = attempt['completion_position'] as int?;
        if ((position != null) != settlement.completed || attempt['findings_scope'] != settlement.findingsScope) {
          throw StateError('Conflicting turn settlement');
        }
        messageId = existing;
      } else if (settlement.completed) {
        position =
            (await tx.query(
                  '''SELECT coalesce(max(completion_position),0)+1 AS position FROM conversation_attempts
          WHERE session_id=? AND lifetime=?''',
                  [sessionId, lifetime],
                )).single['position']!
                as int;
      }
      metadata = settlement.encode(position);
    }
    final found = await tx.query('SELECT $_columns FROM messages WHERE session_id=? AND lifetime=? AND id=?', [
      sessionId,
      lifetime,
      messageId,
    ]);
    if (found.isNotEmpty) {
      final old = Message.fromJson(found.single);
      if (old.sessionId != sessionId || old.role != role || old.content != content || old.metadata != metadata) {
        if (settlement != null) throw StateError('Conflicting turn settlement');
        throw MessageIdentityConflict(messageId);
      }
      return (message: old, inserted: false);
    }
    final row = (await tx.query(
      'UPDATE sessions SET last_cursor = last_cursor + 1 WHERE id = ? RETURNING last_cursor',
      [sessionId],
    )).single;
    final inserted = await tx.query(
      '''
      INSERT INTO messages (id,session_id,lifetime,cursor,role,content,metadata,created_at)
      VALUES (?,?,?,?,?,?,?,?) RETURNING $_columns
    ''',
      [messageId, sessionId, lifetime, row['last_cursor'], role, content, metadata, storedUtcTime(createdAt)],
    );
    final message = Message.fromJson(inserted.single);
    if (role == 'user') await attachments?.accept(tx, message, lifetime);
    if (admission != null) {
      await _admit(tx, sessionId, lifetime, message.id, admission);
      for (final input in channelInputs) {
        await ChannelClaims(tx)
            .admit(ChannelClaims.source(input), input.channelType.name, admission.turnId, original: input);
      }
    }
    if (settlement != null) {
      final changed = await tx.execute(
        '''
        UPDATE conversation_attempts SET answer_id = ?, completion_position = ?, findings_scope=?
        WHERE turn_id = ? AND session_id = ? AND lifetime = ? AND request_id = ? AND answer_id IS NULL
      ''',
        [message.id, position, settlement.findingsScope, settlement.turnId, sessionId, lifetime, settlement.requestId],
      );
      if (changed != 1) throw StateError('The turn no longer owns this request');
      final updated = await tx.query(
        """WITH prior AS (
          SELECT turn_id,dispatch FROM provider_operations WHERE turn_id=? AND session_id=? AND lifetime=? FOR UPDATE
        )
        UPDATE provider_operations p SET dispatch='confirmed',evidence=?
        FROM prior WHERE p.turn_id=prior.turn_id RETURNING prior.dispatch""",
        [settlement.turnId, sessionId, lifetime, message.id],
      );
      if (updated.isNotEmpty && updated.single['dispatch'] != 'claimed') throw StateError('Stale provider result');
    }
    await _index(tx, session, message, lifetime);
    if (settlement != null) {
      final receipt = (
        sessionId: sessionId,
        lifetime: lifetime,
        answerId: message.id,
        position: position,
        settlement: settlement,
      );
      (_pending[backend] ??= {}).add(receipt);
      record!(receipt);
    }
    return (message: message, inserted: true);
  }

  static Future<void> _admit(
    DatabaseBackend tx,
    String sessionId,
    int lifetime,
    String messageId,
    ConversationAdmissionRecord admission,
  ) async {
    await tx.execute(
      '''
      INSERT INTO conversation_attempts (turn_id,session_id,lifetime,request_id,submission_id,revision_id,intent)
      VALUES (?,?,?,?,?,?,?)
    ''',
      [
        admission.turnId,
        sessionId,
        lifetime,
        messageId,
        admission.submissionId,
        admission.revisionId,
        admission.intent,
      ],
    );
  }

  Future<Message> replace(String sessionId, String id, String content, String? metadata, {int? expectedLifetime}) =>
      backend.transaction((tx) => _replace(tx, sessionId, id, content, metadata, expectedLifetime: expectedLifetime));

  Future<Message> _replace(
    DatabaseBackend tx,
    String sessionId,
    String id,
    String content,
    String? metadata, {
    int? expectedLifetime,
  }) async {
    final sessionRow = (await tx.query('SELECT metadata, lifetime FROM sessions WHERE id = ? FOR UPDATE', [
      sessionId,
    ])).single;
    final session = Session.fromJson(_decode(sessionRow));
    if (session.type == SessionType.archive) throw StateError('Archived history is read-only');
    final lifetime = sessionRow['lifetime']! as int;
    if (expectedLifetime != null && expectedLifetime != lifetime) throw StateError('Conversation lifetime changed');
    final row = (await tx.query(
      'UPDATE messages SET content = ?, metadata = ? WHERE session_id = ? AND lifetime = ? AND id = ? RETURNING $_columns',
      [content, metadata, sessionId, lifetime, id],
    )).firstOrNull;
    if (row == null) throw StateError('Message does not exist: $id');
    final updated = Message.fromJson(row);
    await _index(tx, session, updated, lifetime);
    return updated;
  }

  Future<void> _index(DatabaseBackend tx, Session session, Message message, int lifetime) async {
    final document = ConversationIndexProjection.document(
      message: message,
      originType: session.originType,
      retention: session.retention,
      lifetime: lifetime,
    );
    if (document != null) {
      final lexical = PostgresFtsIndex.withinTransaction(
        tx,
        table: PostgresFtsTable.conversationChunks,
        language: language,
      );
      await lexical.upsert([document], userId: SessionService.persistedPrincipal(session));
    }
  }

  /// Pin multi-query reads before advancing a cursor, which can be reused after clear.
  Future<int> currentLifetime(String sessionId) async {
    final row = (await backend.query('SELECT lifetime FROM sessions WHERE id = ?', [sessionId])).firstOrNull;
    if (row == null) throw StateError('Missing session: $sessionId');
    return row['lifetime']! as int;
  }

  Future<List<Message>> readMessages(
    String sessionId, {
    int? lifetime,
    int from = 1,
    int? before,
    int? count,
    String? messageId,
    bool newestFirst = true,
  }) async {
    final rows = await backend.query(
      '''
      SELECT $_columns FROM messages WHERE session_id = ?
        AND lifetime = ${lifetime == null ? '(SELECT lifetime FROM sessions WHERE id = ?)' : '?'} AND cursor >= ?
        ${before == null ? '' : 'AND cursor < ?'}
        ${messageId == null ? '' : 'AND id = ?'}
      ORDER BY cursor ${count != null && newestFirst ? 'DESC' : 'ASC'} ${count == null ? '' : 'LIMIT ?'}
    ''',
      [sessionId, lifetime ?? sessionId, from, ?before, ?messageId, ?count],
    );
    return [for (final row in count == null || !newestFirst ? rows : rows.reversed) Message.fromJson(row)];
  }

  /// Stop at the first oversized original, even if it is the first row in a page.
  /// A null boundary distinguishes a clipped window from a complete transcript.
  Stream<Message?> scanOriginals(String id, int lifetime, int? maxBytes, {bool backwards = false}) async* {
    const size = 32;
    final order = backwards ? 'DESC' : 'ASC';
    final fits = maxBytes == null
        ? 'true'
        : 'sum(octet_length(content) + coalesce(octet_length(metadata),0)) OVER (ORDER BY cursor $order) <= ?';
    int? cursor;
    while (true) {
      final rows = await backend.query(
        '''
        SELECT id,session_id AS "sessionId",cursor,role,created_at AS "createdAt",
               CASE WHEN fits THEN content END AS content, CASE WHEN fits THEN metadata END AS metadata
        FROM (
          SELECT *, $fits AS fits
          FROM messages WHERE session_id=? AND lifetime=?
            ${cursor == null ? '' : 'AND cursor ${backwards ? '<' : '>'} ?'}
          ORDER BY cursor $order LIMIT ?
        ) page ORDER BY cursor $order
        ''',
        [?maxBytes, id, lifetime, ?cursor, size],
      );
      for (final row in rows) {
        if (row['content'] == null) {
          yield null;
          return;
        }
        final message = Message.fromJson(row);
        yield message;
        cursor = message.cursor;
      }
      if (rows.length < size) return;
    }
  }

  /// Keyset pages count eligible members in the caller's predicate while retaining original positions.
  Future<List<Message>> window(
    String sessionId, {
    int? lifetime,
    int? before,
    int from = 1,
    required int count,
    required bool Function(Message) include,
    bool backwards = true,
  }) async {
    final result = <Message>[];
    lifetime ??= await currentLifetime(sessionId);
    while (result.length < count) {
      final page = await readMessages(
        sessionId,
        lifetime: lifetime,
        from: from,
        before: before,
        count: count - result.length,
        newestFirst: backwards,
      );
      if (page.isEmpty) break;
      result.addAll((backwards ? page.reversed : page).where(include));
      if (backwards) {
        before = page.first.cursor;
      } else {
        from = page.last.cursor + 1;
      }
    }
    return backwards ? result.reversed.toList() : result;
  }

  // A disconnect can start recovery before the waiting caller observes the lost COMMIT.
  static final _pending = Expando<Set<_PendingAnswer>>();

  /// Resolves in-flight answer writes by their original attempt without repeating the provider call.
  static Future<void> reconcileSettlements(DatabaseBackend backend) async {
    await PostgresConversations(backend, language: 'simple').reconcileProviders();
    if (_workspaces[backend] case final workspaces?) {
      await PostgresConversations(backend, language: 'simple')._recoverReviews(workspaces);
    }
    final unsettled = _pending[backend];
    if (unsettled == null) return;
    for (final receipt in unsettled.toList()) {
      final rows = await backend.query(
        'SELECT answer_id, completion_position FROM conversation_attempts '
        'WHERE session_id = ? AND lifetime = ? AND turn_id = ? AND request_id = ?',
        [receipt.sessionId, receipt.lifetime, receipt.settlement.turnId, receipt.settlement.requestId],
      );
      final committed =
          rows.singleOrNull?['answer_id'] == receipt.answerId && rows.single['completion_position'] == receipt.position;
      Logger('PostgresConversations')
          .warning('Interrupted answer settlement ${committed ? "committed" : "unconfirmed"}. No dispatch repeated.');
      unsettled.remove(receipt);
    }
  }

  static const _columns = 'id,session_id AS "sessionId",cursor,role,content,metadata,created_at AS "createdAt"';
}
