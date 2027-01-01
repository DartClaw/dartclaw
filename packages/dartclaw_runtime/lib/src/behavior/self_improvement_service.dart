import 'dart:async';

import 'package:dartclaw_core/dartclaw_core.dart'
    show
        CanonicalMemoryCorpus,
        CanonicalMemoryError,
        MemoryCorpusChange,
        MemoryCorpusService,
        MemoryErrorDocument,
        MemoryRole,
        MemorySourceRef;
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

class _WriteOp {
  final Future<void> Function() run;

  new(this.run);
}

/// Records turn failures, guard blocks and crashes in the canonical `errors.md`.
///
/// The document keeps the newest [maxEntries] records, oldest trimmed on write.
class SelfImprovementService {
  static final _log = Logger('SelfImprovementService');

  final int maxEntries;
  final String principal;
  final MemoryCorpusService _corpusService;
  final String Function() _createId;

  final _queue = StreamController<_WriteOp>();
  late final StreamSubscription<void> _queueSub;

  new({
    required MemoryCorpusService corpusService,
    this.maxEntries = 50,
    this.principal = 'owner',
    String Function()? createId,
  }) : _corpusService = corpusService,
       _createId = createId ?? const Uuid().v4 {
    _queueSub = _queue.stream.asyncMap((op) => op.run()).listen((_) {});
  }

  /// Records an error in the canonical corpus. Never throws — logs warnings on failure.
  Future<void> appendError({
    required String errorType,
    required String sessionId,
    required String context,
    String? resolution,
  }) {
    return _enqueue(() async {
      try {
        await _appendCanonicalError(
          errorType: errorType,
          sessionId: sessionId,
          context: context,
          resolution: resolution,
        );
      } catch (e) {
        _log.warning('Failed to write errors.md: $e');
      }
    });
  }

  Future<void> _appendCanonicalError({
    required String errorType,
    required String sessionId,
    required String context,
    required String? resolution,
  }) async {
    final recordedAt = DateTime.now().toUtc();
    while (true) {
      final manifest = await _corpusService.manifest();
      final result = await _corpusService.changeSelected<void>(
        expectedRevision: manifest.collectionRevision,
        include: (role, _) => role == MemoryRole.error,
        prepare: (corpus) => MemoryCorpusChange(
          value: null,
          replacement: _canonicalErrorCorpus(
            corpus,
            errorType: errorType,
            sessionId: sessionId,
            context: context,
            resolution: resolution,
            recordedAt: recordedAt,
          ),
        ),
      );
      if (!result.wasStale) return;
    }
  }

  CanonicalMemoryCorpus _canonicalErrorCorpus(
    CanonicalMemoryCorpus corpus, {
    required String errorType,
    required String sessionId,
    required String context,
    required String? resolution,
    required DateTime recordedAt,
  }) {
    final summary = errorType.trim().isEmpty ? 'UNKNOWN' : errorType.trim();
    final body = [
      context.trim(),
      if (resolution != null && resolution.trim().isNotEmpty) 'Resolution: ${resolution.trim()}',
    ].where((part) => part.isNotEmpty).join('\n\n');
    final session = sessionId.trim();
    final record = CanonicalMemoryError(
      id: _createId(),
      revision: 1,
      summary: summary,
      content: body.isEmpty ? summary : body,
      created: recordedAt,
      updated: recordedAt,
      provenance: MemorySourceRef(
        sourceLocator: 'runtime-error',
        sessionRef: session.isEmpty ? null : session,
        audiencePrincipal: principal,
      ),
    );
    final prior = corpus.errors?.entries ?? const <CanonicalMemoryError>[];
    final existingLimit = maxEntries - 1;
    final retained = maxEntries <= 0
        ? const <CanonicalMemoryError>[]
        : [...prior.skip(prior.length > existingLimit ? prior.length - existingLimit : 0), record];
    return CanonicalMemoryCorpus(
      index: corpus.index,
      topics: corpus.topics,
      archive: corpus.archive,
      observations: corpus.observations,
      learnings: corpus.learnings,
      errors: MemoryErrorDocument(entries: retained),
      audit: corpus.audit,
      verbatimMembers: corpus.verbatimMembers,
    );
  }

  Future<T> _enqueue<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    _queue.add(
      _WriteOp(() async {
        try {
          completer.complete(await fn());
        } catch (e, st) {
          completer.completeError(e, st);
        }
      }),
    );
    return completer.future;
  }

  Future<void> dispose() async {
    await _queue.close();
    await _queueSub.cancel();
  }
}
