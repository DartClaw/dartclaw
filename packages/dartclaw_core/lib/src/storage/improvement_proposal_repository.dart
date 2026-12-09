import 'dart:convert';

import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DatabaseBackend;
import 'package:uuid/uuid.dart';

import '../improvement/improvement_proposal.dart';
import 'stored_time.dart';

/// The improvement proposals, held-back patterns and signal supplies on the shared task backend.
///
/// Every method but [recordPullRequestState], [resolveDraft] and [rejectUnpublished] runs its statements on the backend,
/// so inside a caller's transaction they commit or roll back with it. Those three open their own transaction and must
/// not be called inside another, which throws.
class ImprovementProposalRepository {
  /// Creates the repository on [_backend], the backend the task and run repositories share.
  const new(this._backend);

  final DatabaseBackend _backend;

  static const _proposalColumns =
      'id, project_id, run_id, pattern, problem, fix, target_kind, target, cited_runs_json, evidence_count, state, '
      'kind, url, draft_body, remote_status, state_refreshed_at, created_at, resolved_at';
  static const _heldColumns =
      'project_id, pattern, target_kind, target, problem, cited_runs_json, last_rejected_at, updated_at';

  /// Inserts [proposal] in whatever state it carries.
  ///
  /// Only the intake and the `visual` profile seed create proposals.
  Future<void> insertProposal(ImprovementProposal proposal) async {
    await _backend.execute(
      'INSERT INTO improvement_proposals ($_proposalColumns) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        proposal.id,
        proposal.projectId,
        proposal.runId,
        proposal.pattern,
        proposal.problem,
        proposal.fix,
        proposal.target.kind.wireName,
        proposal.target.value,
        _citedRunsJson(proposal.citedRuns),
        proposal.evidenceCount,
        proposal.state.name,
        proposal.kind?.wireName,
        proposal.url,
        proposal.draftBody,
        proposal.remoteStatus,
        _time(proposal.stateRefreshedAt),
        storedUtcTime(proposal.createdAt),
        _time(proposal.resolvedAt),
      ],
    );
  }

  /// The proposal with [id], or `null`.
  Future<ImprovementProposal?> getProposal(String id) async {
    final rows = await _backend.query('SELECT $_proposalColumns FROM improvement_proposals WHERE id = ?', [id]);
    return rows.isEmpty ? null : _proposalFromRow(rows.single);
  }

  /// Lists proposals matching every set filter, newest first (`createdAt`, then `id`, descending).
  Future<List<ImprovementProposal>> listProposals({
    String? projectId,
    Set<ImprovementProposalState>? states,
    String? runId,
    int limit = 100,
    int offset = 0,
  }) async {
    final where = <String>[];
    final params = <Object?>[];
    if (projectId != null) {
      where.add('project_id = ?');
      params.add(projectId);
    }
    if (runId != null) {
      where.add('run_id = ?');
      params.add(runId);
    }
    if (states != null) {
      if (states.isEmpty) return const [];
      where.add('state IN (${List.filled(states.length, '?').join(', ')})');
      params.addAll(states.map((state) => state.name));
    }
    final rows = await _backend.query(
      '''
      SELECT $_proposalColumns FROM improvement_proposals
      ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}
      ORDER BY created_at DESC, id DESC
      LIMIT ? OFFSET ?
      ''',
      [...params, limit, offset],
    );
    return rows.map(_proposalFromRow).toList(growable: false);
  }

  /// The open proposal for [pattern] and [target] in [projectId], compared through [normalizePattern], or `null`.
  Future<ImprovementProposal?> findOpenProposal({
    required String projectId,
    required String pattern,
    required ProposalTarget target,
  }) async {
    final rows = await _backend.query(
      "SELECT $_proposalColumns FROM improvement_proposals WHERE project_id = ? AND state = 'open' AND target_kind = ?",
      [projectId, target.kind.wireName],
    );
    final key = normalizePattern(pattern);
    for (final row in rows) {
      final proposal = _proposalFromRow(row);
      if (normalizePattern(proposal.pattern) == key && proposal.target.sameAs(target)) return proposal;
    }
    return null;
  }

  /// Records proposal [id]'s pull request at [url]; `false` unless it is open and not yet published.
  Future<bool> setPullRequest(String id, {required String url}) =>
      _publish(id, ImprovementProposalKind.pullRequest, url: url);

  /// Records proposal [id]'s issue or patch draft [body]; `false` unless it is open and not yet published.
  ///
  /// Throws [ArgumentError] for [ImprovementProposalKind.pullRequest], which [setPullRequest] records.
  Future<bool> setDraft(String id, {required ImprovementProposalKind kind, required String body}) {
    if (kind == ImprovementProposalKind.pullRequest) {
      throw ArgumentError.value(kind, 'kind', 'a pull request is recorded with setPullRequest');
    }
    return _publish(id, kind, body: body);
  }

  Future<bool> _publish(String id, ImprovementProposalKind kind, {String? url, String? body}) async {
    final changed = await _backend.execute(
      "UPDATE improvement_proposals SET kind = ?, url = ?, draft_body = ? WHERE id = ? AND state = 'open' AND kind IS NULL",
      [kind.wireName, url, body, id],
    );
    return changed == 1;
  }

  /// Records GitHub's answer for an open pull-request proposal; `false` for any other proposal.
  ///
  /// A move to [ImprovementProposalState.approved] or [ImprovementProposalState.rejected] sets the resolved time to
  /// [refreshedAt], and a rejection also sets the pattern's rejection time, in one transaction of its own.
  Future<bool> recordPullRequestState(
    String id, {
    required String remoteStatus,
    required ImprovementProposalState state,
    required DateTime refreshedAt,
  }) => _resolve(
    id,
    kinds: const {ImprovementProposalKind.pullRequest},
    state: state,
    at: refreshedAt,
    remoteStatus: remoteStatus,
  );

  /// Resolves an open issue or patch draft as [state] at [at]; `false` for any other proposal.
  ///
  /// [issueUrl] records a filed issue and applies to an issue draft only. A rejection also sets the pattern's
  /// rejection time, in one transaction of its own. Throws [ArgumentError] when [state] is
  /// [ImprovementProposalState.open].
  Future<bool> resolveDraft(
    String id, {
    required ImprovementProposalState state,
    required DateTime at,
    String? issueUrl,
  }) {
    if (state == ImprovementProposalState.open) {
      throw ArgumentError.value(state, 'state', 'a draft resolves as approved or rejected');
    }
    return _resolve(
      id,
      kinds: issueUrl == null
          ? const {ImprovementProposalKind.issueDraft, ImprovementProposalKind.patchDraft}
          : const {ImprovementProposalKind.issueDraft},
      state: state,
      at: at,
      issueUrl: issueUrl,
    );
  }

  /// Rejects an open proposal that was never published (it has no kind) at [at]; `false` for any other proposal.
  ///
  /// Like a draft's rejection, it also sets the pattern's rejection time, in one transaction of its own. An unpublished
  /// proposal is never approved.
  Future<bool> rejectUnpublished(String id, {required DateTime at}) =>
      _resolve(id, kinds: const {null}, state: ImprovementProposalState.rejected, at: at);

  Future<bool> _resolve(
    String id, {
    required Set<ImprovementProposalKind?> kinds,
    required ImprovementProposalState state,
    required DateTime at,
    String? remoteStatus,
    String? issueUrl,
  }) => _backend.transaction((tx) async {
    final named = [for (final kind in kinds) ?kind?.wireName];
    final kindMatches = [
      if (kinds.contains(null)) 'kind IS NULL',
      if (named.isNotEmpty) 'kind IN (${List.filled(named.length, '?').join(', ')})',
    ].join(' OR ');
    final resolved = state != ImprovementProposalState.open;
    final time = storedUtcTime(at);
    // One guarded statement, so a publish or resolution committing concurrently makes it match no row.
    final rows = await tx.query(
      '''
      UPDATE improvement_proposals
      SET state = ?, remote_status = COALESCE(?, remote_status), state_refreshed_at = COALESCE(?, state_refreshed_at),
        url = COALESCE(?, url), resolved_at = ?
      WHERE id = ? AND state = 'open' AND ($kindMatches)
      RETURNING $_proposalColumns
      ''',
      [state.name, remoteStatus, remoteStatus == null ? null : time, issueUrl, resolved ? time : null, id, ...named],
    );
    if (rows.isEmpty) return false;
    final proposal = _proposalFromRow(rows.single);
    if (state == ImprovementProposalState.rejected) {
      await tx.execute(
        '''
        INSERT INTO improvement_held_patterns (id, $_heldColumns) VALUES (?, ?, ?, ?, ?, ?, '[]', ?, ?)
        ON CONFLICT (id) DO UPDATE SET last_rejected_at = excluded.last_rejected_at, updated_at = excluded.updated_at
        ''',
        [
          _heldId(proposal.projectId, proposal.pattern, proposal.target),
          proposal.projectId,
          normalizePattern(proposal.pattern),
          proposal.target.kind.wireName,
          proposal.target.value,
          proposal.problem,
          time,
          time,
        ],
      );
    }
    return true;
  });

  /// The held-back record for [pattern] and [target] in [projectId], compared through [normalizePattern], or `null`.
  Future<HeldBackPattern?> heldPattern({
    required String projectId,
    required String pattern,
    required ProposalTarget target,
  }) async {
    final rows = await _backend.query('SELECT $_heldColumns FROM improvement_held_patterns WHERE id = ?', [
      _heldId(projectId, pattern, target),
    ]);
    return rows.isEmpty ? null : _heldFromRow(rows.single);
  }

  /// Every held-back record of [projectId], most recently updated first.
  Future<List<HeldBackPattern>> listHeldPatterns(String projectId) async {
    final rows = await _backend.query(
      'SELECT $_heldColumns FROM improvement_held_patterns WHERE project_id = ? ORDER BY updated_at DESC, id DESC',
      [projectId],
    );
    return rows.map(_heldFromRow).toList(growable: false);
  }

  /// Writes [pattern] over the record for its project, pattern and target, creating it if absent.
  Future<void> upsertHeldPattern(HeldBackPattern pattern) async {
    await _backend.execute(
      '''
      INSERT INTO improvement_held_patterns (id, $_heldColumns) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT (id) DO UPDATE SET pattern = excluded.pattern, target = excluded.target,
        problem = excluded.problem, cited_runs_json = excluded.cited_runs_json,
        last_rejected_at = excluded.last_rejected_at, updated_at = excluded.updated_at
      ''',
      [
        _heldId(pattern.projectId, pattern.pattern, pattern.target),
        pattern.projectId,
        normalizePattern(pattern.pattern),
        pattern.target.kind.wireName,
        pattern.target.value,
        pattern.problem,
        _citedRunsJson(pattern.citedRuns),
        _time(pattern.lastRejectedAt),
        storedUtcTime(pattern.updatedAt),
      ],
    );
  }

  /// Deletes the held-back record for [pattern] and [target] in [projectId], if any.
  Future<void> deleteHeldPattern({
    required String projectId,
    required String pattern,
    required ProposalTarget target,
  }) async {
    await _backend.execute('DELETE FROM improvement_held_patterns WHERE id = ?', [_heldId(projectId, pattern, target)]);
  }

  /// Records what [supply]'s run was supplied, merging into an earlier read of the same run.
  ///
  /// A repeat read unions the runs (keeping each run's newest signal time) and the aliases, and keeps the later
  /// `readUntil`.
  Future<void> recordSupply(SignalSupply supply) async {
    final earlier = await supplyFor(supply.runId);
    final runs = {...?earlier?.runs};
    for (final run in supply.runs.values) {
      final known = runs[run.id];
      if (known == null || run.signalAt.isAfter(known.signalAt)) runs[run.id] = run;
    }
    final readUntil = earlier != null && earlier.readUntil.isAfter(supply.readUntil)
        ? earlier.readUntil
        : supply.readUntil;
    await _backend.execute(
      '''
      INSERT INTO improvement_signal_reads (run_id, project_id, read_until, supplied_json, read_at, completed_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT (run_id) DO UPDATE SET read_until = excluded.read_until, supplied_json = excluded.supplied_json,
        read_at = excluded.read_at
      ''',
      [
        supply.runId,
        supply.projectId,
        storedUtcTime(readUntil),
        jsonEncode({
          'runs': [for (final run in runs.values) run.toJson()],
          'aliases': {...?earlier?.aliases, ...supply.aliases},
        }),
        storedUtcTime(supply.readAt),
        _time(supply.completedAt),
      ],
    );
  }

  /// What [runId] was supplied, or `null` when it read no signals.
  Future<SignalSupply?> supplyFor(String runId) async {
    final rows = await _backend.query(
      'SELECT run_id, project_id, read_until, supplied_json, read_at, completed_at FROM improvement_signal_reads '
      'WHERE run_id = ?',
      [runId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final supplied = jsonDecode(row['supplied_json'] as String) as Map<String, dynamic>;
    return SignalSupply(
      runId: row['run_id'] as String,
      projectId: row['project_id'] as String,
      readUntil: DateTime.parse(row['read_until'] as String),
      runs: {
        for (final json in (supplied['runs'] as List).cast<Map<String, dynamic>>())
          json['id'] as String: CitedRun.fromJson(json),
      },
      aliases: (supplied['aliases'] as Map).cast<String, String>(),
      readAt: DateTime.parse(row['read_at'] as String),
      completedAt: _parse(row['completed_at']),
    );
  }

  /// Marks [runId]'s supply completed at [at]; `false` when it read no signals or already completed.
  Future<bool> completeSupply(String runId, DateTime at) async {
    final changed = await _backend.execute(
      'UPDATE improvement_signal_reads SET completed_at = ? WHERE run_id = ? AND completed_at IS NULL',
      [storedUtcTime(at), runId],
    );
    return changed == 1;
  }

  /// The latest `readUntil` among [projectId]'s completed supplies, or `null` when none completed.
  Future<DateTime?> watermark(String projectId) async {
    final rows = await _backend.query(
      'SELECT MAX(read_until) AS watermark FROM improvement_signal_reads WHERE project_id = ? AND completed_at IS NOT NULL',
      [projectId],
    );
    return _parse(rows.single['watermark']);
  }

  ImprovementProposal _proposalFromRow(Map<String, Object?> row) {
    final kind = row['kind'] as String?;
    return ImprovementProposal(
      id: row['id'] as String,
      projectId: row['project_id'] as String,
      runId: row['run_id'] as String,
      pattern: row['pattern'] as String,
      problem: row['problem'] as String,
      fix: row['fix'] as String,
      target: _target(row),
      citedRuns: _citedRuns(row['cited_runs_json'] as String),
      evidenceCount: row['evidence_count'] as int,
      kind: kind == null
          ? null
          : ImprovementProposalKind.tryParse(kind) ??
                (throw FormatException('Unknown improvement proposal kind', kind)),
      url: row['url'] as String?,
      draftBody: row['draft_body'] as String?,
      state:
          ImprovementProposalState.tryParse(row['state'] as String) ??
          (throw FormatException('Unknown improvement proposal state', row['state'])),
      remoteStatus: row['remote_status'] as String?,
      stateRefreshedAt: _parse(row['state_refreshed_at']),
      createdAt: DateTime.parse(row['created_at'] as String),
      resolvedAt: _parse(row['resolved_at']),
    );
  }

  HeldBackPattern _heldFromRow(Map<String, Object?> row) => HeldBackPattern(
    projectId: row['project_id'] as String,
    pattern: row['pattern'] as String,
    target: _target(row),
    problem: row['problem'] as String,
    citedRuns: _citedRuns(row['cited_runs_json'] as String),
    lastRejectedAt: _parse(row['last_rejected_at']),
    updatedAt: DateTime.parse(row['updated_at'] as String),
  );

  static ProposalTarget _target(Map<String, Object?> row) => ProposalTarget(
    kind:
        ProposalTargetKind.tryParse(row['target_kind'] as String) ??
        (throw FormatException('Unknown proposal target kind', row['target_kind'])),
    value: row['target'] as String,
  );

  static List<CitedRun> _citedRuns(String json) =>
      (jsonDecode(json) as List).cast<Map<String, dynamic>>().map(CitedRun.fromJson).toList(growable: false);

  static String _citedRunsJson(List<CitedRun> runs) => jsonEncode([for (final run in runs) run.toJson()]);

  // A v5 UUID over the comparison form, so every spelling of one pattern and target names one row.
  static String _heldId(String projectId, String pattern, ProposalTarget target) => const Uuid().v5(
    Namespace.url.value,
    'dartclaw:improvement-held-pattern:$projectId\u0000${normalizePattern(pattern)}\u0000${target.kind.wireName}'
    '\u0000${target.key}',
  );

  static String? _time(DateTime? time) => time == null ? null : storedUtcTime(time);

  static DateTime? _parse(Object? value) => value == null ? null : DateTime.parse(value as String);
}
