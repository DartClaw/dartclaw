import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';

import '../concurrency/repo_lock.dart';
import '../storage/atomic_write.dart';
import '../task/task_status.dart';
import '../task/workflow_task_service.dart';

/// What a [ThreadBinding] ties its thread to.
enum ThreadBindingKind(final String _targetKey) {
  /// A DartClaw task that inbound replies in the thread can discuss.
  task('taskId'),

  /// A workflow run: the thread is where the run posts, and routes nothing.
  run('runId'),
}

/// An immutable record binding a channel thread to a DartClaw task or workflow run.
///
/// The binding maps a `(channelType, threadId)` pair to a target.
class ThreadBinding {
  /// The channel type name (e.g., `'googlechat'`).
  final String channelType;

  /// The thread identity the channel's declared capability reads from an inbound
  /// message in the thread (e.g., `'spaces/AAAA/threads/CCCC'`).
  final String threadId;

  /// Whether [targetId] names a task or a run.
  final ThreadBindingKind kind;

  /// The task ID or run ID this thread is bound to.
  final String targetId;

  /// When the binding was created.
  final DateTime createdAt;

  /// When a message was last routed through this binding.
  final DateTime lastActivity;

  /// Creates a binding of [kind].
  const new _({
    required this.channelType,
    required this.threadId,
    required this.kind,
    required this.targetId,
    required this.createdAt,
    required this.lastActivity,
  });

  /// Creates a binding that associates the thread with [taskId].
  const new task({
    required String channelType,
    required String threadId,
    required String taskId,
    required DateTime createdAt,
    required DateTime lastActivity,
  }) : this._(
         channelType: channelType,
         threadId: threadId,
         kind: ThreadBindingKind.task,
         targetId: taskId,
         createdAt: createdAt,
         lastActivity: lastActivity,
       );

  /// Creates a binding that holds the thread a run posts into.
  const new run({
    required String channelType,
    required String threadId,
    required String runId,
    required DateTime createdAt,
    required DateTime lastActivity,
  }) : this._(
         channelType: channelType,
         threadId: threadId,
         kind: ThreadBindingKind.run,
         targetId: runId,
         createdAt: createdAt,
         lastActivity: lastActivity,
       );

  /// Compound in-memory key for this binding.
  static String key(String channelType, String threadId) => '$channelType::$threadId';

  String get _key => key(channelType, threadId);

  /// Returns a new binding with [lastActivity] updated.
  ThreadBinding copyWith({DateTime? lastActivity}) {
    return ThreadBinding._(
      channelType: channelType,
      threadId: threadId,
      kind: kind,
      targetId: targetId,
      createdAt: createdAt,
      lastActivity: lastActivity ?? this.lastActivity,
    );
  }

  /// Serializes to a JSON map with ISO 8601 timestamps.
  ///
  /// A task binding keeps the `taskId` key every earlier row used; a run
  /// binding is keyed `runId`.
  Map<String, dynamic> toJson() => {
    'channelType': channelType,
    'threadId': threadId,
    'kind': kind.name,
    kind._targetKey: targetId,
    'createdAt': createdAt.toIso8601String(),
    'lastActivity': lastActivity.toIso8601String(),
  };

  /// Deserializes from a JSON map. Legacy task rows may omit `kind` and carry
  /// an unused `sessionKey`.
  factory fromJson(Map<String, dynamic> json) {
    final kind = switch (json['kind']) {
      null || 'task' => ThreadBindingKind.task,
      'run' => ThreadBindingKind.run,
      final other => throw FormatException('Unknown thread binding kind "$other"'),
    };
    return ThreadBinding._(
      channelType: json['channelType'] as String,
      threadId: json['threadId'] as String,
      kind: kind,
      targetId: json[kind._targetKey] as String,
      createdAt: DateTime.parse(json['createdAt'] as String),
      lastActivity: DateTime.parse(json['lastActivity'] as String),
    );
  }

  // Activity changes on every reply without replacing the binding.
  (ThreadBindingKind, String, DateTime) get _identity => (kind, targetId, createdAt);
}

/// Persisted store for [ThreadBinding] records.
///
/// Synchronous lookups see only committed bindings. Mutations publish in order
/// after atomic replacement of the JSON file.
class ThreadBindingStore(final File _file) {
  static final _log = Logger('ThreadBindingStore');

  final _lock = RepoLock();
  var _bindings = <String, ThreadBinding>{};

  /// Loads existing bindings from [_file].
  ///
  /// Every well-formed row is kept, whichever channels are registered by now: a
  /// row nothing can resolve is retired by the idle sweep or [reconcile], never
  /// here. If the file does not exist or contains invalid JSON, starts with an
  /// empty map and logs a warning.
  Future<void> load() => _lock.acquire(_file.path, () async {
    _bindings = {};
    if (!_file.existsSync()) {
      _log.fine('Thread bindings file not found — starting empty');
      return;
    }

    try {
      final content = await _file.readAsString();
      final decoded = jsonDecode(content);
      if (decoded is! List) {
        _log.warning('Thread bindings file is not a JSON array — starting empty');
        return;
      }
      for (final entry in decoded) {
        if (entry is! Map<String, dynamic>) continue;
        try {
          final binding = ThreadBinding.fromJson(entry);
          _bindings[binding._key] = binding;
        } catch (e) {
          _log.warning('Skipping malformed thread binding entry: $e');
        }
      }
      _log.fine('Loaded ${_bindings.length} thread binding(s)');
    } on FormatException catch (e) {
      _log.warning('Thread bindings file contains invalid JSON — starting empty: $e');
    } on Exception catch (e) {
      _log.warning('Failed to load thread bindings — starting empty: $e');
    }
  });

  /// Creates or overwrites a binding. Persists immediately.
  Future<void> create(ThreadBinding binding) => _mutate((next) {
    next[binding._key] = binding;
  });

  /// Claims a free thread for a non-terminal task. A missing status means
  /// there is no such task. An existing binding is never overwritten.
  Future<({TaskStatus? status, ThreadBinding? existing})> bindTask(ThreadBinding binding, WorkflowTaskService tasks) =>
      _mutate((next) async {
        if (binding.kind != ThreadBindingKind.task) throw ArgumentError.value(binding.kind, 'kind');
        // Read under the same lock as terminal cleanup. A later transition queues
        // cleanup behind this write, even if it happens during file replacement.
        final status = (await tasks.get(binding.targetId))?.status;
        final existing = next[binding._key];
        if (status != null && !status.terminal && existing == null) next[binding._key] = binding;
        return (status: status, existing: existing);
      });

  /// Returns the binding for [channelType] + [threadId], or `null`.
  ThreadBinding? lookupByThread(String channelType, String threadId) =>
      _bindings[ThreadBinding.key(channelType, threadId)];

  /// Returns all task bindings whose target is [taskId].
  List<ThreadBinding> lookupByTask(String taskId) => _lookupByTarget(ThreadBindingKind.task, taskId);

  /// Returns all run bindings whose target is [runId].
  List<ThreadBinding> lookupByRun(String runId) => _lookupByTarget(ThreadBindingKind.run, runId);

  List<ThreadBinding> _lookupByTarget(ThreadBindingKind kind, String targetId) {
    return _bindings.values
        .where((binding) => binding.kind == kind && binding.targetId == targetId)
        .toList(growable: false);
  }

  /// Records a reply to a task binding and returns its task ID after persisting activity.
  ///
  /// Returns null for a missing binding or a workflow run binding.
  Future<String?> recordTaskReply(String channelType, String threadId, DateTime timestamp) => _mutate((next) {
    final key = ThreadBinding.key(channelType, threadId);
    final binding = next[key];
    if (binding == null || binding.kind != ThreadBindingKind.task) return null;
    next[key] = binding.copyWith(lastActivity: timestamp);
    return binding.targetId;
  });

  /// Removes a binding only if it still matches [expected] when supplied.
  Future<bool> delete(String channelType, String threadId, {ThreadBinding? expected}) => _mutate((next) {
    final key = ThreadBinding.key(channelType, threadId);
    if (expected != null && next[key]?._identity != expected._identity) return false;
    return next.remove(key) != null;
  });

  /// Removes every binding for a task, or returns null without removing any if one is outside the caller's scope.
  Future<List<ThreadBinding>?> deleteTaskBindingsIfAllowed(String taskId, bool Function(ThreadBinding) allows) =>
      _mutate((next) {
        final bindings = lookupByTask(taskId);
        if (!bindings.every(allows)) return null;
        return _remove(next, bindings);
      });

  /// Removes all task bindings for [taskId]. Persists before returning.
  ///
  /// Returns the removed bindings, or an empty list if none existed.
  Future<List<ThreadBinding>> deleteByTaskId(String taskId) => deleteByTarget(ThreadBindingKind.task, taskId);

  /// Removes all bindings of [kind] for [targetId]. Persists before returning.
  ///
  /// Returns the removed bindings, or an empty list if none existed.
  Future<List<ThreadBinding>> deleteByTarget(ThreadBindingKind kind, String targetId) =>
      _removeWhere((binding) => binding.kind == kind && binding.targetId == targetId);

  /// Removes task bindings whose [ThreadBinding.lastActivity] is before [cutoff].
  ///
  /// Run bindings are exempt: a run's thread lives as long as the run, which can
  /// sit at an approval for longer than any idle timeout. Persists before
  /// returning if any entries were removed. Returns the list of removed bindings.
  Future<List<ThreadBinding>> removeExpiredBindings(DateTime cutoff) =>
      _removeWhere((binding) => binding.kind == ThreadBindingKind.task && binding.lastActivity.isBefore(cutoff));

  /// Removes bindings whose target is not among [activeTaskIds] or [activeRunIds].
  ///
  /// Persists if any entries were removed. Returns the count of pruned bindings.
  Future<int> reconcile({required Set<String> activeTaskIds, required Set<String> activeRunIds}) async {
    final removed = await _removeWhere((binding) {
      final active = switch (binding.kind) {
        ThreadBindingKind.task => activeTaskIds,
        ThreadBindingKind.run => activeRunIds,
      };
      return !active.contains(binding.targetId);
    });
    return removed.length;
  }

  Future<List<ThreadBinding>> _removeWhere(bool Function(ThreadBinding) matches) =>
      _mutate((next) => _remove(next, next.values.where(matches).toList()));

  List<ThreadBinding> _remove(Map<String, ThreadBinding> next, List<ThreadBinding> removed) {
    for (final binding in removed) {
      next.remove(binding._key);
    }
    return removed;
  }

  Future<T> _mutate<T>(FutureOr<T> Function(Map<String, ThreadBinding>) change) => _lock.acquire(_file.path, () async {
    final next = {..._bindings};
    final result = await change(next);
    if (next.length != _bindings.length || next.keys.any((key) => next[key] != _bindings[key])) {
      await atomicWriteJson(_file, next.values.map((binding) => binding.toJson()).toList());
      _bindings = next;
    }
    return result;
  });
}
