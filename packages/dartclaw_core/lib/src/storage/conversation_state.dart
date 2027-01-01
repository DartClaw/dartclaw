enum SubmissionCommitState { preparing, committed, integrityFailed }

enum ConversationWorkState {
  accepted,
  queued,
  held,
  dispatching,
  running,
  stopping,
  uncertain,
  completed,
  failed,
  cancelled,
  removed;

  bool get isTerminal => this == completed || this == failed || this == cancelled || this == removed;
}

enum ConversationRecordKind { tool, approval, contextChange }

enum ConversationRecordState {
  running,
  succeeded,
  failed,
  blocked,
  pending,
  resolving,
  approved,
  rejected,
  expired,
  unavailable,
}

final class const ConversationDisplayRecord({
  required final String id,
  required final String attemptId,
  required final String turnId,
  required final ConversationRecordKind kind,
  required final ConversationRecordState state,
  required final String label,
  final String? arguments,
  final String? result,
  final bool isTruncated = false,
  final int? elapsedMs,
  final DateTime? expiresAt,
  required final DateTime createdAt,
  required final DateTime updatedAt,
}) {
  static const _unset = Object();

  bool get isPendingApproval => kind == ConversationRecordKind.approval && state == ConversationRecordState.pending;

  ConversationDisplayRecord copyWith({
    ConversationRecordState? state,
    Object? result = _unset,
    bool? isTruncated,
    Object? elapsedMs = _unset,
    DateTime? updatedAt,
  }) => ConversationDisplayRecord(
    id: id,
    attemptId: attemptId,
    turnId: turnId,
    kind: kind,
    state: state ?? this.state,
    label: label,
    arguments: arguments,
    result: identical(result, _unset) ? this.result : result as String?,
    isTruncated: isTruncated ?? this.isTruncated,
    elapsedMs: identical(elapsedMs, _unset) ? this.elapsedMs : elapsedMs as int?,
    expiresAt: expiresAt,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'attemptId': attemptId,
    'turnId': turnId,
    'kind': kind.name,
    'state': state.name,
    'label': label,
    if (arguments != null) 'arguments': arguments,
    if (result != null) 'result': result,
    'isTruncated': isTruncated,
    if (elapsedMs != null) 'elapsedMs': elapsedMs,
    if (expiresAt != null) 'expiresAt': expiresAt!.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  factory fromJson(Map<String, dynamic> json) => ConversationDisplayRecord(
    id: json['id'] as String,
    attemptId: json['attemptId'] as String,
    turnId: json['turnId'] as String,
    kind: ConversationRecordKind.values.byName(json['kind'] as String),
    state: ConversationRecordState.values.byName(json['state'] as String),
    label: json['label'] as String,
    arguments: json['arguments'] as String?,
    result: json['result'] as String?,
    isTruncated: json['isTruncated'] as bool? ?? false,
    elapsedMs: json['elapsedMs'] as int?,
    expiresAt: json['expiresAt'] == null ? null : DateTime.parse(json['expiresAt'] as String),
    createdAt: DateTime.parse(json['createdAt'] as String),
    updatedAt: DateTime.parse(json['updatedAt'] as String),
  );
}

enum ConversationBranchKind { retry, edit, fork }

final class const ConversationBranchLink({
  required final String mutationId,
  required final ConversationBranchKind kind,
  required final String sourceSessionId,
  required final String sourceMessageId,
  final String? intent,
  final String? sourceAttemptId,
  required final String destinationSessionId,
  required final String destinationMessageId,
  final String? destinationAttemptId,

  /// Only an explicit reservation can create a missing destination. An older
  /// interrupted link could already have dispatched work in a deleted session.
  final bool creationPending = false,
  final bool completed = true,
  required final DateTime createdAt,
}) {
  ConversationBranchLink copyWith({
    String? destinationMessageId,
    String? destinationAttemptId,
    bool? creationPending,
    bool? completed,
  }) => ConversationBranchLink(
    mutationId: mutationId,
    kind: kind,
    sourceSessionId: sourceSessionId,
    sourceMessageId: sourceMessageId,
    intent: intent,
    sourceAttemptId: sourceAttemptId,
    destinationSessionId: destinationSessionId,
    destinationMessageId: destinationMessageId ?? this.destinationMessageId,
    destinationAttemptId: destinationAttemptId ?? this.destinationAttemptId,
    creationPending: creationPending ?? this.creationPending,
    completed: completed ?? this.completed,
    createdAt: createdAt,
  );

  Map<String, Object?> toJson() => {
    'mutationId': mutationId,
    'kind': kind.name,
    'sourceSessionId': sourceSessionId,
    'sourceMessageId': sourceMessageId,
    if (intent != null) 'intent': intent,
    if (sourceAttemptId != null) 'sourceAttemptId': sourceAttemptId,
    'destinationSessionId': destinationSessionId,
    'destinationMessageId': destinationMessageId,
    if (destinationAttemptId != null) 'destinationAttemptId': destinationAttemptId,
    if (creationPending) 'creationPending': true,
    'completed': completed,
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  factory fromJson(Map<String, dynamic> json) => ConversationBranchLink(
    mutationId: json['mutationId'] as String,
    kind: ConversationBranchKind.values.byName(json['kind'] as String),
    sourceSessionId: json['sourceSessionId'] as String,
    sourceMessageId: json['sourceMessageId'] as String,
    intent: json['intent'] as String?,
    sourceAttemptId: json['sourceAttemptId'] as String?,
    destinationSessionId: json['destinationSessionId'] as String,
    destinationMessageId: json['destinationMessageId'] as String,
    destinationAttemptId: json['destinationAttemptId'] as String?,
    creationPending: json['creationPending'] as bool? ?? false,
    completed: json['completed'] as bool? ?? true,
    createdAt: DateTime.parse(json['createdAt'] as String),
  );
}

/// Selectable context captured at ordinary-conversation admission.
final class const EffectiveConversationContext({
  required final String? projectId,
  required final String directory,
  required final String referenceRoot,
  required final String provider,
  final String? model,
  final String? effort,
}) {
  Map<String, Object?> toJson() => {
    'projectId': projectId,
    'directory': directory,
    'referenceRoot': referenceRoot,
    'provider': provider,
    if (model != null) 'model': model,
    if (effort != null) 'effort': effort,
  };

  factory fromJson(Map<String, dynamic> json) => EffectiveConversationContext(
    projectId: json['projectId'] as String?,
    directory: json['directory'] as String,
    referenceRoot: json['referenceRoot'] as String,
    provider: json['provider'] as String,
    model: json['model'] as String?,
    effort: json['effort'] as String?,
  );
}

enum ContextMeasurementAvailability { measured, stale, unavailable, unsupported }

/// Session-scoped provider observation shown by effective-context surfaces.
final class SessionContextTelemetry({
  required final String sessionId,
  required final String source,
  required final DateTime observedAt,
  required final ContextMeasurementAvailability availability,
  final int? usedTokens,
  final int? contextWindowTokens,
  final String? contextId,
  List<Map<String, String>> behaviorFiles = const [],
  final bool memoryContributed = false,
}) {
  final List<Map<String, String>> behaviorFiles = List.unmodifiable(
    behaviorFiles.map(Map<String, String>.unmodifiable),
  );

  int? get usagePercent => switch ((availability, usedTokens, contextWindowTokens)) {
    (ContextMeasurementAvailability.measured, final int used, final int window) when used >= 0 && window > 0 =>
      ((used / window) * 100).clamp(0, 100).floor(),
    _ => null,
  };

  Map<String, Object?> toJson() => {
    'sessionId': sessionId,
    'source': source,
    'observedAt': observedAt.toUtc().toIso8601String(),
    'availability': availability.name,
    if (usedTokens != null) 'usedTokens': usedTokens,
    if (contextWindowTokens != null) 'contextWindowTokens': contextWindowTokens,
    if (contextId != null) 'contextId': contextId,
    'behaviorFiles': behaviorFiles,
    'memoryContributed': memoryContributed,
  };

  factory fromJson(Map<String, dynamic> json) => SessionContextTelemetry(
    sessionId: json['sessionId'] as String,
    source: json['source'] as String,
    observedAt: DateTime.parse(json['observedAt'] as String),
    availability: ContextMeasurementAvailability.values.byName(json['availability'] as String),
    usedTokens: json['usedTokens'] as int?,
    contextWindowTokens: json['contextWindowTokens'] as int?,
    contextId: json['contextId'] as String?,
    behaviorFiles: (json['behaviorFiles'] as List<dynamic>? ?? const [])
        .map((item) => Map<String, String>.from(item as Map))
        .toList(growable: false),
    memoryContributed: json['memoryContributed'] as bool? ?? false,
  );
}

final class const ConversationAttachmentManifest({
  required final String id,
  required final String filename,
  required final String mediaType,
  required final int size,
  required final String digest,
}) {
  Map<String, Object> toJson() => {
    'id': id,
    'filename': filename,
    'mediaType': mediaType,
    'size': size,
    'digest': digest,
  };

  factory fromJson(Map<String, dynamic> json) => ConversationAttachmentManifest(
    id: json['id'] as String,
    filename: json['filename'] as String,
    mediaType: json['mediaType'] as String,
    size: json['size'] as int,
    digest: json['digest'] as String,
  );
}

final class ConversationSubmissionClaim({
  required final String submissionId,
  required final String revisionId,
  final String? replacesRevisionId,
  required final String messageId,
  final String? attemptId,
  final String? queueId,
  required final String payloadDigest,
  required final String message,
  List<Map<String, dynamic>> references = const [],
  List<ConversationAttachmentManifest> attachments = const [],
  required final SubmissionCommitState commitState,
  required final ConversationWorkState workState,
  final String? turnId,
  final String? detail,
  required final DateTime createdAt,
  required final DateTime updatedAt,
  final EffectiveConversationContext? admittedContext,
}) {
  static const _unset = Object();
  final List<Map<String, dynamic>> references = List.unmodifiable(
    references.map((item) => Map<String, dynamic>.unmodifiable(item)),
  );
  final List<ConversationAttachmentManifest> attachments = List.unmodifiable(attachments);

  bool get isQueueItem => queueId != null && workState != ConversationWorkState.removed;

  ConversationSubmissionClaim copyWith({
    String? revisionId,
    Object? replacesRevisionId = _unset,
    String? payloadDigest,
    String? message,
    List<Map<String, dynamic>>? references,
    List<ConversationAttachmentManifest>? attachments,
    Object? attemptId = _unset,
    Object? queueId = _unset,
    SubmissionCommitState? commitState,
    ConversationWorkState? workState,
    Object? turnId = _unset,
    Object? detail = _unset,
    DateTime? updatedAt,
    Object? admittedContext = _unset,
  }) => ConversationSubmissionClaim(
    submissionId: submissionId,
    revisionId: revisionId ?? this.revisionId,
    replacesRevisionId: identical(replacesRevisionId, _unset) ? this.replacesRevisionId : replacesRevisionId as String?,
    messageId: messageId,
    attemptId: identical(attemptId, _unset) ? this.attemptId : attemptId as String?,
    queueId: identical(queueId, _unset) ? this.queueId : queueId as String?,
    payloadDigest: payloadDigest ?? this.payloadDigest,
    message: message ?? this.message,
    references: references ?? this.references,
    attachments: attachments ?? this.attachments,
    commitState: commitState ?? this.commitState,
    workState: workState ?? this.workState,
    turnId: identical(turnId, _unset) ? this.turnId : turnId as String?,
    detail: identical(detail, _unset) ? this.detail : detail as String?,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    admittedContext: identical(admittedContext, _unset)
        ? this.admittedContext
        : admittedContext as EffectiveConversationContext?,
  );

  Map<String, Object?> toJson() => {
    'submissionId': submissionId,
    'revisionId': revisionId,
    if (replacesRevisionId != null) 'replacesRevisionId': replacesRevisionId,
    'messageId': messageId,
    if (attemptId != null) 'attemptId': attemptId,
    if (queueId != null) 'queueId': queueId,
    'payloadDigest': payloadDigest,
    'message': message,
    'references': references,
    'attachments': attachments.map((attachment) => attachment.toJson()).toList(growable: false),
    'commitState': commitState.name,
    'workState': workState.name,
    if (turnId != null) 'turnId': turnId,
    if (detail != null) 'detail': detail,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (admittedContext != null) 'admittedContext': admittedContext!.toJson(),
  };

  factory fromJson(Map<String, dynamic> json) => ConversationSubmissionClaim(
    submissionId: json['submissionId'] as String,
    revisionId: json['revisionId'] as String,
    replacesRevisionId: json['replacesRevisionId'] as String?,
    messageId: json['messageId'] as String,
    attemptId: json['attemptId'] as String?,
    queueId: json['queueId'] as String?,
    payloadDigest: json['payloadDigest'] as String,
    message: json['message'] as String,
    references: (json['references'] as List<dynamic>? ?? const [])
        .map((item) => Map<String, dynamic>.from(item as Map))
        .toList(growable: false),
    attachments: (json['attachments'] as List<dynamic>? ?? const [])
        .map((item) => ConversationAttachmentManifest.fromJson(Map<String, dynamic>.from(item as Map)))
        .toList(growable: false),
    commitState: SubmissionCommitState.values.byName(json['commitState'] as String),
    workState: ConversationWorkState.values.byName(json['workState'] as String),
    turnId: json['turnId'] as String?,
    detail: json['detail'] as String?,
    createdAt: DateTime.parse(json['createdAt'] as String),
    updatedAt: DateTime.parse(json['updatedAt'] as String),
    admittedContext: json['admittedContext'] is Map
        ? EffectiveConversationContext.fromJson(Map<String, dynamic>.from(json['admittedContext'] as Map))
        : null,
  );
}

final class ConversationState({
  /// A dispatch view omits historical claims and display records. Never use it to authenticate replay or edit history.
  final bool dispatchOnly = false,
  final int revision = 0,

  /// Changes on an in-place clear even though the session ID is preserved.
  final int lifetime = 0,
  final DateTime? clearedAt,
  final bool clearing = false,
  List<ConversationSubmissionClaim> submissions = const [],
  final EffectiveConversationContext? currentContext,
  final EffectiveConversationContext? nextContext,
  final SessionContextTelemetry? telemetry,
  List<ConversationDisplayRecord> records = const [],
  List<ConversationBranchLink> branches = const [],

  /// The members of [records] that storage already holds.
  final Set<ConversationDisplayRecord> storedRecords = const {},
}) {
  final List<ConversationSubmissionClaim> submissions = List.unmodifiable(submissions);
  final List<ConversationDisplayRecord> records = List.unmodifiable(records);
  final List<ConversationBranchLink> branches = List.unmodifiable(branches);

  ConversationSubmissionClaim? _latest(Iterable<ConversationSubmissionClaim> items) =>
      items.fold<ConversationSubmissionClaim?>(
        null,
        (prior, item) => prior == null || item.updatedAt.isAfter(prior.updatedAt) ? item : prior,
      );

  /// The records a store that keeps them individually has to write.
  Iterable<ConversationDisplayRecord> get changedRecords => records.where((record) => !storedRecords.contains(record));

  /// Includes the latest disposition so that the inbox survives an empty queue.
  List<String> get dispatchIds {
    final latest = _latest(submissions);
    return [
      for (final item in submissions)
        if (!item.workState.isTerminal || identical(item, latest)) item.submissionId,
    ];
  }

  /// Projects only the fields needed to sort, filter and label inbox rows.
  ConversationInboxSummary get inboxSummary {
    final active = _latest(submissions.where((item) => !item.workState.isTerminal));
    return ConversationInboxSummary(
      revision: revision,
      latest: _latest(submissions)?.workState,
      runningSince: active?.updatedAt,
      waiting: records.any((record) => record.isPendingApproval),
      context: nextContext ?? currentContext,
      children: [
        for (final link in branches)
          if (link.completed) link.destinationSessionId,
      ],
    );
  }

  /// Projects only the fields needed to list attention events.
  ConversationAttentionView get attentionView => ConversationAttentionView(
    summary: inboxSummary,
    submissions: [
      for (final item in submissions)
        (
          submissionId: item.submissionId,
          attemptId: item.attemptId,
          messageId: item.messageId,
          workState: item.workState,
          detail: item.detail,
          updatedAt: item.updatedAt,
        ),
    ],
    records: records,
  );

  ConversationSubmissionClaim? findSubmission(String submissionId) {
    for (final submission in submissions) {
      if (submission.submissionId == submissionId) return submission;
    }
    return null;
  }

  ConversationSubmissionClaim? findQueueItem(String queueId) {
    for (final submission in submissions) {
      if (submission.queueId == queueId && submission.workState != ConversationWorkState.removed) return submission;
    }
    return null;
  }

  List<ConversationSubmissionClaim> get queue =>
      submissions.where((submission) => submission.isQueueItem).toList(growable: false)
        ..sort((left, right) => left.createdAt.compareTo(right.createdAt));

  bool includesMessage(String messageId, {String? activeMessageId}) {
    if (clearing) return false;
    final submission = submissions.where((item) => item.messageId == messageId).firstOrNull;
    if (submission == null || messageId == activeMessageId) return true;
    return switch (submission.workState) {
      ConversationWorkState.dispatching ||
      ConversationWorkState.running ||
      ConversationWorkState.stopping ||
      ConversationWorkState.uncertain ||
      ConversationWorkState.completed ||
      ConversationWorkState.failed ||
      ConversationWorkState.cancelled => true,
      ConversationWorkState.accepted ||
      ConversationWorkState.queued ||
      ConversationWorkState.held ||
      ConversationWorkState.removed => false,
    };
  }

  ConversationState put(ConversationSubmissionClaim submission) {
    final next = [...submissions];
    final index = next.indexWhere((item) => item.submissionId == submission.submissionId);
    if (index == -1) {
      next.add(submission);
    } else {
      next[index] = submission;
    }
    return _next(submissions: next);
  }

  ConversationDisplayRecord? findRecord(String id) => records.where((record) => record.id == id).firstOrNull;

  ConversationState putRecord(ConversationDisplayRecord record) {
    final next = [...records];
    final index = next.indexWhere((item) => item.id == record.id);
    if (index == -1) {
      next.add(record);
    } else {
      next[index] = record;
    }
    return _next(records: next);
  }

  ConversationBranchLink? findBranch(String mutationId) =>
      branches.where((branch) => branch.mutationId == mutationId).firstOrNull;

  ConversationState putBranch(ConversationBranchLink branch) {
    final existing = findBranch(branch.mutationId);
    if (existing != null &&
        existing.kind == branch.kind &&
        existing.sourceSessionId == branch.sourceSessionId &&
        existing.sourceMessageId == branch.sourceMessageId &&
        existing.intent == branch.intent &&
        existing.sourceAttemptId == branch.sourceAttemptId &&
        existing.destinationSessionId == branch.destinationSessionId &&
        existing.destinationMessageId == branch.destinationMessageId &&
        existing.destinationAttemptId == branch.destinationAttemptId &&
        existing.creationPending == branch.creationPending &&
        existing.completed == branch.completed) {
      return this;
    }
    return _next(branches: [...branches.where((item) => item.mutationId != branch.mutationId), branch]);
  }

  /// [persist] is false while the caller still has to check the current revision.
  ConversationState stageContext(EffectiveConversationContext context, {bool persist = true}) =>
      _next(increment: persist ? 1 : 0, nextContext: context);

  /// Stages [context] and its visible marker as one revision.
  ConversationState moveContext(EffectiveConversationContext context, ConversationDisplayRecord marker) =>
      _next(nextContext: context, records: [...records, marker]);

  ConversationState admitContext(EffectiveConversationContext context) => _next(currentContext: context);

  ConversationState recordTelemetry(SessionContextTelemetry value) => _next(telemetry: value);

  ConversationState presentHistoricalTelemetry() {
    final last = telemetry;
    if (last == null || last.availability != ContextMeasurementAvailability.measured) return this;
    return _next(
      increment: 0,
      telemetry: SessionContextTelemetry(
        sessionId: last.sessionId,
        source: last.source,
        observedAt: last.observedAt,
        availability: ContextMeasurementAvailability.stale,
        behaviorFiles: last.behaviorFiles,
        memoryContributed: last.memoryContributed,
      ),
    );
  }

  ConversationState bumpRevision() => _next();

  ConversationState beginClear(DateTime now) => clearing
      ? this
      : ConversationState(
          revision: revision + 1,
          lifetime: lifetime + 1,
          clearedAt: now.toUtc(),
          clearing: true,
          nextContext: nextContext ?? currentContext,
        );

  ConversationState finishClear() =>
      ConversationState(revision: revision, lifetime: lifetime, clearedAt: clearedAt, nextContext: nextContext);

  ConversationState _next({
    int increment = 1,
    List<ConversationSubmissionClaim>? submissions,
    List<ConversationDisplayRecord>? records,
    List<ConversationBranchLink>? branches,
    EffectiveConversationContext? currentContext,
    EffectiveConversationContext? nextContext,
    SessionContextTelemetry? telemetry,
  }) => ConversationState(
    dispatchOnly: dispatchOnly,
    revision: revision + increment,
    lifetime: lifetime,
    clearedAt: clearedAt,
    clearing: clearing,
    submissions: submissions ?? this.submissions,
    records: records ?? this.records,
    branches: branches ?? this.branches,
    currentContext: currentContext ?? this.currentContext,
    nextContext: nextContext ?? this.nextContext,
    telemetry: telemetry ?? this.telemetry,
    storedRecords: storedRecords,
  );

  Map<String, Object> toJson() => {
    'revision': revision,
    if (lifetime != 0) 'lifetime': lifetime,
    if (clearedAt != null) 'clearedAt': clearedAt!.toIso8601String(),
    if (clearing) 'clearing': true,
    'submissions': submissions.map((submission) => submission.toJson()).toList(growable: false),
    'records': records.map((record) => record.toJson()).toList(growable: false),
    'branches': branches.map((branch) => branch.toJson()).toList(growable: false),
    if (currentContext != null) 'currentContext': currentContext!.toJson(),
    if (nextContext != null) 'nextContext': nextContext!.toJson(),
    if (telemetry != null) 'telemetry': telemetry!.toJson(),
  };

  factory fromJson(Map<String, dynamic> json, {bool dispatchOnly = false}) {
    final records = (json['records'] as List<dynamic>? ?? const [])
        .map((item) => ConversationDisplayRecord.fromJson(Map<String, dynamic>.from(item as Map)))
        .toList(growable: false);
    return ConversationState(
      dispatchOnly: dispatchOnly,
      revision: json['revision'] as int? ?? 0,
      lifetime: json['lifetime'] as int? ?? 0,
      clearedAt: json['clearedAt'] is String ? DateTime.parse(json['clearedAt'] as String) : null,
      clearing: json['clearing'] as bool? ?? false,
      submissions: (json['submissions'] as List<dynamic>? ?? const [])
          .map((item) => ConversationSubmissionClaim.fromJson(Map<String, dynamic>.from(item as Map)))
          .toList(growable: false),
      records: records,
      storedRecords: records.toSet(),
      branches: (json['branches'] as List<dynamic>? ?? const [])
          .map((item) => ConversationBranchLink.fromJson(Map<String, dynamic>.from(item as Map)))
          .toList(growable: false),
      currentContext: json['currentContext'] is Map
          ? EffectiveConversationContext.fromJson(Map<String, dynamic>.from(json['currentContext'] as Map))
          : null,
      nextContext: json['nextContext'] is Map
          ? EffectiveConversationContext.fromJson(Map<String, dynamic>.from(json['nextContext'] as Map))
          : null,
      telemetry: json['telemetry'] is Map
          ? SessionContextTelemetry.fromJson(Map<String, dynamic>.from(json['telemetry'] as Map))
          : null,
    );
  }
}

/// The outcome of one request, without its original text or references.
typedef ConversationSubmissionOutcome = ({
  String submissionId,
  String? attemptId,
  String messageId,
  ConversationWorkState workState,
  String? detail,
  DateTime updatedAt,
});

/// The inbox summary, display records and request outcomes behind the attention feed.
final class const ConversationAttentionView({
  required final ConversationInboxSummary summary,
  required final List<ConversationSubmissionOutcome> submissions,
  required final List<ConversationDisplayRecord> records,
}) {
  int get revision => summary.revision;
}

/// A body-free projection written with each conversation revision.
final class const ConversationInboxSummary({
  required final int revision,
  required final bool waiting,
  required final List<String> children,
  final DateTime? runningSince,
  final ConversationWorkState? latest,
  final EffectiveConversationContext? context,
}) {
  Map<String, Object> toJson() => {
    'revision': revision,
    'waiting': waiting,
    'children': children,
    if (runningSince != null) 'runningSince': runningSince!.toUtc().toIso8601String(),
    if (latest != null) 'latest': latest!.name,
    if (context != null) 'context': context!.toJson(),
  };

  factory fromJson(Map<String, dynamic> json) => ConversationInboxSummary(
    revision: json['revision'] as int,
    waiting: json['waiting'] as bool,
    children: (json['children'] as List).cast<String>(),
    runningSince: json['runningSince'] == null ? null : DateTime.parse(json['runningSince'] as String),
    latest: json['latest'] == null ? null : ConversationWorkState.values.byName(json['latest'] as String),
    context: json['context'] == null
        ? null
        : EffectiveConversationContext.fromJson(json['context'] as Map<String, dynamic>),
  );
}
