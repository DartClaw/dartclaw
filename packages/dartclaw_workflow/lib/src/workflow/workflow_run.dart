import 'package:dartclaw_core/dartclaw_core.dart' show RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:logging/logging.dart';

const _sentinel = Object();

final _log = Logger('WorkflowExecutionCursor');

/// Persisted binding between a workflow run and its shared worktree.
class WorkflowWorktreeBinding {
  /// Resolver key that identifies the shared worktree slot within the run.
  final String key;

  /// Absolute filesystem path of the shared worktree.
  final String path;

  /// Branch or ref attached inside the shared worktree.
  final String branch;

  /// Workflow run that owns the binding.
  final String workflowRunId;

  /// Creates a [WorkflowWorktreeBinding] value.
  const new({required this.key, required this.path, required this.branch, required this.workflowRunId});

  /// The [key] of a run's shared worktree, or of one map/foreach item's
  /// worktree when [mapIterationIndex] is given.
  static String keyFor(String workflowRunId, {int? mapIterationIndex}) =>
      mapIterationIndex == null ? workflowRunId : '$workflowRunId:map:$mapIterationIndex';

  /// Returns a copy of this binding with the given fields replaced.
  WorkflowWorktreeBinding copyWith({String? key, String? path, String? branch, String? workflowRunId}) =>
      WorkflowWorktreeBinding(
        key: key ?? this.key,
        path: path ?? this.path,
        branch: branch ?? this.branch,
        workflowRunId: workflowRunId ?? this.workflowRunId,
      );

  /// Serializes this binding to a JSON-ready map.
  Map<String, dynamic> toJson() => {'key': key, 'path': path, 'branch': branch, 'workflowRunId': workflowRunId};

  /// Reconstructs a [WorkflowWorktreeBinding] from its JSON representation.
  factory fromJson(Map<String, dynamic> json) => WorkflowWorktreeBinding(
    key: json['key'] as String,
    path: json['path'] as String,
    branch: json['branch'] as String,
    workflowRunId: json['workflowRunId'] as String,
  );
}

/// Node kinds that can be resumed via a persisted execution cursor.
enum WorkflowExecutionCursorNodeType {
  /// Resumes a [loop] node.
  loop,

  /// Resumes a sequential [foreach] sub-pipeline node.
  foreach,
}

/// Persisted cursor for resuming workflow execution without replaying settled work.
class WorkflowExecutionCursor {
  /// Active node kind being resumed.
  final WorkflowExecutionCursorNodeType nodeType;

  /// ID of the active loop or iteration-controller node.
  final String nodeId;

  /// Step index that anchors the node within the flattened step list.
  final int stepIndex;

  /// Active loop step ID when resuming a loop node.
  final String? stepId;

  /// Active loop iteration, or the first iteration beyond the cap on terminal exhaustion.
  final int? iteration;

  /// Total item count when resuming a foreach node.
  final int? totalItems;

  /// Settled map iteration indices.
  final List<int> completedIndices;

  /// Failed map iteration indices.
  final List<int> failedIndices;

  /// Cancelled map iteration indices.
  final List<int> cancelledIndices;

  /// Index-ordered map results; pending slots remain null.
  final List<dynamic> resultSlots;

  /// Completed foreach child step IDs for in-flight iteration indices.
  final Map<int, List<String>> completedSubStepIdsByIndex;

  /// Creates a [WorkflowExecutionCursor] value.
  const new({
    required this.nodeType,
    required this.nodeId,
    required this.stepIndex,
    this.stepId,
    this.iteration,
    this.totalItems,
    this.completedIndices = const [],
    this.failedIndices = const [],
    this.cancelledIndices = const [],
    this.resultSlots = const [],
    this.completedSubStepIdsByIndex = const {},
  });

  /// Creates a cursor for resuming a loop node.
  factory loop({required String loopId, required int stepIndex, required int iteration, String? stepId}) =>
      WorkflowExecutionCursor(
        nodeType: WorkflowExecutionCursorNodeType.loop,
        nodeId: loopId,
        stepIndex: stepIndex,
        stepId: stepId,
        iteration: iteration,
      );

  /// Creates a cursor for resuming a foreach/sub-pipeline node.
  factory foreach({
    required String stepId,
    required int stepIndex,
    required int totalItems,
    List<int> completedIndices = const [],
    List<int> failedIndices = const [],
    List<int> cancelledIndices = const [],
    List<dynamic> resultSlots = const [],
    Map<int, List<String>> completedSubStepIdsByIndex = const {},
  }) => WorkflowExecutionCursor(
    nodeType: WorkflowExecutionCursorNodeType.foreach,
    nodeId: stepId,
    stepIndex: stepIndex,
    totalItems: totalItems,
    completedIndices: List<int>.from(completedIndices),
    failedIndices: List<int>.from(failedIndices),
    cancelledIndices: List<int>.from(cancelledIndices),
    resultSlots: List<dynamic>.from(resultSlots),
    completedSubStepIdsByIndex: _copyCompletedSubSteps(completedSubStepIdsByIndex),
  );

  /// Serializes this cursor to a JSON-ready map.
  Map<String, dynamic> toJson() => {
    'nodeType': nodeType.name,
    'nodeId': nodeId,
    'stepIndex': stepIndex,
    if (stepId != null) 'stepId': stepId,
    if (iteration != null) 'iteration': iteration,
    if (totalItems != null) 'totalItems': totalItems,
    if (completedIndices.isNotEmpty) 'completedIndices': List<int>.from(completedIndices),
    if (failedIndices.isNotEmpty) 'failedIndices': List<int>.from(failedIndices),
    if (cancelledIndices.isNotEmpty) 'cancelledIndices': List<int>.from(cancelledIndices),
    if (resultSlots.isNotEmpty) 'resultSlots': List<dynamic>.from(resultSlots),
    if (completedSubStepIdsByIndex.isNotEmpty)
      'completedSubStepIdsByIndex': completedSubStepIdsByIndex.map((key, value) => MapEntry('$key', value)),
  };

  /// Reconstructs a [WorkflowExecutionCursor] from its JSON representation.
  ///
  /// Returns null for a `nodeType` this version does not recognize – a run
  /// persisted by an older version resumes from its node boundary instead of
  /// failing to deserialize.
  static WorkflowExecutionCursor? fromJson(Map<String, dynamic> json) {
    final rawNodeType = json['nodeType'] as String?;
    final nodeType = WorkflowExecutionCursorNodeType.values.asNameMap()[rawNodeType];
    if (nodeType == null) {
      _log.warning(
        'Unrecognized workflow execution cursor nodeType "$rawNodeType"; discarding the cursor and '
        'restarting the node from its boundary.',
      );
      return null;
    }
    return WorkflowExecutionCursor(
      nodeType: nodeType,
      nodeId: json['nodeId'] as String,
      stepIndex: (json['stepIndex'] as num?)?.toInt() ?? 0,
      stepId: json['stepId'] as String?,
      iteration: (json['iteration'] as num?)?.toInt(),
      totalItems: (json['totalItems'] as num?)?.toInt(),
      completedIndices: _toIntList(json['completedIndices']),
      failedIndices: _toIntList(json['failedIndices']),
      cancelledIndices: _toIntList(json['cancelledIndices']),
      resultSlots: _toDynamicList(json['resultSlots']),
      completedSubStepIdsByIndex: _toCompletedSubSteps(json['completedSubStepIdsByIndex']),
    );
  }
}

/// Runtime representation of a workflow execution.
class WorkflowRun {
  static const stopPendingKey = '_pause.stopPending';

  /// Whether a connected pause still lacks confirmation from the task executor.
  bool get executionStopPending => contextJson.containsKey(stopPendingKey);

  /// Task stops awaiting confirmation after a completed pause request.
  List<String> get unconfirmedStopTaskIds => switch (contextJson[stopPendingKey]) {
    final List<Object?> ids => ids.cast<String>(),
    _ => const [],
  };

  /// Unique identifier for this run.
  final String id;

  /// Name of the workflow definition being executed.
  final String definitionName;

  /// Current lifecycle status.
  final WorkflowRunStatus status;

  /// Serialized context snapshot. A full `data` snapshot is authoritative on resume.
  final Map<String, dynamic> contextJson;

  /// Variable bindings provided at workflow start.
  final Map<String, String> variablesJson;

  /// When this run was created.
  final DateTime startedAt;

  /// When this run was last updated.
  final DateTime updatedAt;

  /// When this run reached a terminal state.
  final DateTime? completedAt;

  /// Error or hold message when status is paused, awaitingApproval, or failed.
  final String? errorMessage;

  /// Known lower bound of tokens consumed across all steps.
  final int totalTokens;

  /// Whether every agent step's token usage was measured.
  final bool tokenUsageComplete;

  /// Index of the currently executing or next step.
  final int currentStepIndex;

  /// Serialized workflow definition snapshot (definition at start time).
  final Map<String, dynamic> definitionJson;

  /// Generalized execution cursor for node-oriented crash recovery.
  final WorkflowExecutionCursor? executionCursor;

  /// Persisted workflow-owned shared worktree bindings for this run.
  final List<WorkflowWorktreeBinding> workflowWorktrees;

  /// Where this run was started. Fixed at start; [copyWith] cannot change it.
  final RunOrigin origin;

  /// Last persisted workflow-owned shared worktree binding, retained for
  /// compatibility with single-binding callers.
  WorkflowWorktreeBinding? get workflowWorktree => workflowWorktrees.isEmpty ? null : workflowWorktrees.last;

  /// Creates a [WorkflowRun] value.
  new({
    required this.id,
    required this.definitionName,
    this.status = WorkflowRunStatus.pending,
    this.contextJson = const {},
    this.variablesJson = const {},
    required this.startedAt,
    required this.updatedAt,
    this.completedAt,
    this.errorMessage,
    this.totalTokens = 0,
    this.tokenUsageComplete = true,
    this.currentStepIndex = 0,
    this.definitionJson = const {},
    this.executionCursor,
    WorkflowWorktreeBinding? workflowWorktree,
    List<WorkflowWorktreeBinding> workflowWorktrees = const [],
    this.origin = RunOrigin.unknown,
  }) : workflowWorktrees = List<WorkflowWorktreeBinding>.unmodifiable(
         workflowWorktrees.isNotEmpty
             ? workflowWorktrees
             : (workflowWorktree == null ? const <WorkflowWorktreeBinding>[] : [workflowWorktree]),
       );

  /// Returns a copy with selected fields replaced.
  WorkflowRun copyWith({
    String? id,
    String? definitionName,
    WorkflowRunStatus? status,
    Map<String, dynamic>? contextJson,
    Map<String, String>? variablesJson,
    DateTime? startedAt,
    DateTime? updatedAt,
    Object? completedAt = _sentinel,
    Object? errorMessage = _sentinel,
    int? totalTokens,
    bool? tokenUsageComplete,
    int? currentStepIndex,
    Map<String, dynamic>? definitionJson,
    Object? executionCursor = _sentinel,
    Object? workflowWorktree = _sentinel,
    Object? workflowWorktrees = _sentinel,
  }) => WorkflowRun(
    id: id ?? this.id,
    definitionName: definitionName ?? this.definitionName,
    status: status ?? this.status,
    contextJson: contextJson ?? this.contextJson,
    variablesJson: variablesJson ?? this.variablesJson,
    startedAt: startedAt ?? this.startedAt,
    updatedAt: updatedAt ?? this.updatedAt,
    completedAt: identical(completedAt, _sentinel) ? this.completedAt : completedAt as DateTime?,
    errorMessage: identical(errorMessage, _sentinel) ? this.errorMessage : errorMessage as String?,
    totalTokens: totalTokens ?? this.totalTokens,
    tokenUsageComplete: tokenUsageComplete ?? this.tokenUsageComplete,
    currentStepIndex: currentStepIndex ?? this.currentStepIndex,
    definitionJson: definitionJson ?? this.definitionJson,
    executionCursor: identical(executionCursor, _sentinel)
        ? this.executionCursor
        : executionCursor as WorkflowExecutionCursor?,
    workflowWorktree: identical(workflowWorktree, _sentinel) ? null : workflowWorktree as WorkflowWorktreeBinding?,
    workflowWorktrees: identical(workflowWorktrees, _sentinel)
        ? this.workflowWorktrees
        : workflowWorktrees as List<WorkflowWorktreeBinding>,
    origin: origin,
  );

  /// Serializes this run to a JSON-ready map.
  Map<String, dynamic> toJson() => {
    'id': id,
    'definitionName': definitionName,
    'status': status.name,
    'contextJson': Map<String, dynamic>.from(contextJson),
    'variablesJson': Map<String, String>.from(variablesJson),
    'startedAt': startedAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    if (completedAt != null) 'completedAt': completedAt!.toIso8601String(),
    if (errorMessage != null) 'errorMessage': errorMessage,
    'totalTokens': totalTokens,
    'tokenUsageComplete': tokenUsageComplete,
    'currentStepIndex': currentStepIndex,
    'definitionJson': Map<String, dynamic>.from(definitionJson),
    if (executionCursor != null) 'executionCursor': executionCursor!.toJson(),
    if (workflowWorktrees.isNotEmpty)
      'workflowWorktrees': workflowWorktrees.map((binding) => binding.toJson()).toList(),
    'origin': origin.toJson(),
  };

  /// Reconstructs a [WorkflowRun] from its JSON representation.
  factory fromJson(Map<String, dynamic> json) => WorkflowRun(
    id: json['id'] as String,
    definitionName: json['definitionName'] as String,
    status: WorkflowRunStatus.values.byName(json['status'] as String),
    contextJson: _toStringDynamicMap(json['contextJson']),
    variablesJson: _toStringStringMap(json['variablesJson']),
    startedAt: DateTime.parse(json['startedAt'] as String),
    updatedAt: DateTime.parse(json['updatedAt'] as String),
    completedAt: json['completedAt'] != null ? DateTime.parse(json['completedAt'] as String) : null,
    errorMessage: json['errorMessage'] as String?,
    totalTokens: (json['totalTokens'] as int?) ?? 0,
    tokenUsageComplete: json['tokenUsageComplete'] == true,
    currentStepIndex: (json['currentStepIndex'] as int?) ?? 0,
    definitionJson: _toStringDynamicMap(json['definitionJson']),
    executionCursor: _toExecutionCursor(json['executionCursor']),
    workflowWorktrees: _toWorkflowWorktreeBindings(json['workflowWorktrees'] ?? json['workflowWorktree']),
    origin: RunOrigin.fromJson(json['origin']),
  );
}

Map<String, dynamic> _toStringDynamicMap(Object? value) =>
    value == null ? const {} : Map<String, dynamic>.from(value as Map);

Map<String, String> _toStringStringMap(Object? value) =>
    value == null ? const {} : Map<String, String>.from(value as Map);

List<int> _toIntList(Object? value) =>
    value == null ? const [] : (value as List).map((item) => (item as num).toInt()).toList(growable: false);

List<dynamic> _toDynamicList(Object? value) => value == null ? const [] : List<dynamic>.from(value as List);

Map<int, List<String>> _copyCompletedSubSteps(Map<int, List<String>> value) => {
  for (final entry in value.entries) entry.key: List<String>.from(entry.value),
};

Map<int, List<String>> _toCompletedSubSteps(Object? value) {
  if (value == null) return const {};
  final raw = Map<String, dynamic>.from(value as Map);
  return {
    for (final entry in raw.entries)
      int.parse(entry.key): (entry.value as List).whereType<String>().toList(growable: false),
  };
}

WorkflowExecutionCursor? _toExecutionCursor(Object? value) =>
    value == null ? null : WorkflowExecutionCursor.fromJson(Map<String, dynamic>.from(value as Map));

WorkflowWorktreeBinding? _toWorkflowWorktreeBinding(Object? value) =>
    value == null ? null : WorkflowWorktreeBinding.fromJson(Map<String, dynamic>.from(value as Map));

List<WorkflowWorktreeBinding> _toWorkflowWorktreeBindings(Object? value) {
  if (value == null) return const [];
  if (value is List) {
    return value
        .map((item) => WorkflowWorktreeBinding.fromJson(Map<String, dynamic>.from(item as Map)))
        .toList(growable: false);
  }
  final single = _toWorkflowWorktreeBinding(value);
  return single == null ? const [] : [single];
}
