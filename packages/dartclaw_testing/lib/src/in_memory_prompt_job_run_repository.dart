import 'package:dartclaw_core/dartclaw_core.dart';

import 'unused_database_backend.dart';

/// In-memory prompt-job run repository for tests that do not exercise SQL; it holds [store]d records and answers
/// [list], [count] and [countBySession] with the production filter and order.
///
/// [listCalls] and [countCalls] record each read, so a test can bound how often a caller reads.
final class InMemoryPromptJobRunRepository extends PromptJobRunRepository {
  new() : super(const UnusedDatabaseBackend('prompt-job run repository'));

  final List<PromptJobRun> _runs = [];

  /// Each [list] call's filter, limit and offset, in call order.
  final List<({PromptJobRunFilter filter, int limit, int offset})> listCalls = [];

  /// Each [count] call's filter, in call order.
  final List<PromptJobRunFilter> countCalls = [];

  @override
  Future<bool> store(PromptJobRun run) async {
    if (_runs.any((stored) => stored.id == run.id && stored.status == .completed)) return false;
    _runs
      ..removeWhere((stored) => stored.id == run.id)
      ..add(run);
    return true;
  }

  @override
  Future<List<PromptJobRun>> list(
    PromptJobRunFilter filter, {
    int limit = 50,
    int offset = 0,
    bool summary = false,
  }) async {
    listCalls.add((filter: filter, limit: limit, offset: offset));
    return _matching(filter).skip(offset).take(limit > 500 ? 500 : limit).toList(growable: false);
  }

  @override
  Future<int> count(PromptJobRunFilter filter) async {
    countCalls.add(filter);
    return _matching(filter).length;
  }

  @override
  Future<Map<String, int>> countBySession(Iterable<String> sessionIds) async {
    final ids = sessionIds.toSet();
    final counts = <String, int>{};
    for (final run in _runs) {
      if (run.sessionId case final id? when ids.contains(id)) counts[id] = (counts[id] ?? 0) + 1;
    }
    return counts;
  }

  List<PromptJobRun> _matching(PromptJobRunFilter filter) =>
      _runs
          .where(
            (run) =>
                (filter.jobId == null || run.jobId == filter.jobId) &&
                (filter.status == null || run.status == filter.status) &&
                (filter.since == null || !run.startedAt.isBefore(filter.since!)) &&
                (filter.until == null || !run.startedAt.isAfter(filter.until!)),
          )
          .toList()
        ..sort((a, b) {
          final byStart = b.startedAt.compareTo(a.startedAt);
          return byStart != 0 ? byStart : b.id.compareTo(a.id);
        });
}
