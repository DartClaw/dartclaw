import 'dart:convert';

import 'workflow_output_contract.dart';
import 'workflow_turn_adapter.dart';

/// The stored result must be readable by the same executor after a restart.
/// Offline evidence and live callbacks both pass this boundary before settlement.
abstract final class WorkflowEffectResult {
  static void validate(String slot, Map<String, dynamic> saved) {
    try {
      switch (slot.split(':').first) {
        case 'publish':
          publish(saved);
        case 'land':
          land(saved);
        case 'promote':
          promote(saved);
        case 'initialize':
          initialize(saved);
        case 'capture':
          capture(saved);
        case 'bash':
          bash(bashStepId(slot, saved), saved);
        case 'commit':
          commit(saved);
        case 'cleanup':
          if (slot.startsWith('cleanup:_merge_resolve.')) {
            if (saved.length != 1 || !saved.containsKey('error') || saved['error'] is! String?) _invalid();
          } else if (saved.isNotEmpty) {
            _invalid();
          }
        default:
          _invalid();
      }
    } on ReservedWorkflowOutput {
      _invalid();
    } on TypeError {
      _invalid();
    } on ArgumentError {
      _invalid();
    } on FormatException {
      _invalid();
    }
  }

  /// A step ID can itself contain ":{". Only a complete scope follows the ID.
  static String bashStepId(String slot, Map<String, dynamic> saved) {
    final outputs = saved['outputs'] as Map<String, dynamic>;
    for (final key in outputs.keys) {
      if (!key.endsWith('.status')) continue;
      final step = key.substring(0, key.length - '.status'.length);
      final prefix = 'bash:$step:';
      if (step.isEmpty || !slot.startsWith(prefix)) continue;
      try {
        if (jsonDecode(slot.substring(prefix.length)) is Map) return step;
      } on FormatException {
        continue;
      }
    }
    _invalid();
  }

  static Never _invalid() => throw StateError('Workflow result does not match the recorded operation');

  static List<String> _strings(Object? items) {
    if (items is! List || items.any((item) => item is! String)) _invalid();
    return items.cast<String>();
  }

  static WorkflowGitIntegrationBranchResult initialize(Map<String, dynamic> initialized) {
    final result = WorkflowGitIntegrationBranchResult(
      integrationBranch: initialized['branch'] as String,
      note: initialized['note'] as String?,
    );
    if (result.integrationBranch.trim().isEmpty) _invalid();
    return result;
  }

  static WorkflowGitPublishResult publish(Map<String, dynamic> saved) {
    final result = WorkflowGitPublishResult(
      status: WorkflowPublishStatus.fromJson(saved['status'] as String),
      branch: saved['branch'] as String,
      remote: saved['remote'] as String,
      prUrl: saved['prUrl'] as String,
      error: saved['error'] as String?,
      heldPaths: _strings(saved['heldPaths']),
      heldCandidate: saved['heldCandidate'] as String?,
      heldDestination: saved['heldDestination'] as String?,
      heldWorktreePath: saved['heldWorktreePath'] as String?,
      warnings: _strings(saved['warnings']),
    );
    if (result.status == WorkflowPublishStatus.held && (result.heldCandidate?.trim().isEmpty ?? true)) _invalid();
    return result;
  }

  static WorkflowGitLandingResult land(Map<String, dynamic> saved) => switch (saved) {
    {'keptReason': null} when saved.length == 1 => const WorkflowGitLandingResult.landed(),
    {'keptReason': String reason} when saved.length == 1 && reason.trim().isNotEmpty => WorkflowGitLandingResult.kept(
      reason,
    ),
    _ => _invalid(),
  };

  static WorkflowGitPromotionResult promote(Map<String, dynamic> saved) {
    return switch (saved) {
      {'commit': String sha} when saved.length == 1 && sha.trim().isNotEmpty => WorkflowGitPromotionSuccess(
        commitSha: sha,
      ),
      {'paths': List<dynamic> paths, 'candidate': String candidate}
          when candidate.trim().isNotEmpty &&
              saved.keys.every(const {'paths', 'candidate', 'destination', 'source', 'worktree'}.contains) =>
        WorkflowGitPromotionHeld(
          _strings(paths),
          candidate: candidate,
          destination: saved['destination'] as String?,
          worktreePath: saved['source'] as String?,
          destinationWorktreePath: saved['worktree'] as String?,
        ),
      {'files': List<dynamic> files, 'details': String details} when saved.length == 2 => WorkflowGitPromotionConflict(
        conflictingFiles: _strings(files),
        details: details,
      ),
      {'error': String message} when saved.length == 1 => WorkflowGitPromotionError(message),
      {'serialize': true} when saved.length == 1 => const WorkflowGitPromotionSerializeRemaining(),
      _ => _invalid(),
    };
  }

  static ({String? sha, bool isDirty, String? cleanupError}) capture(Map<String, dynamic> saved) =>
      (sha: saved['sha'] as String?, isDirty: saved['dirty'] as bool, cleanupError: saved['error'] as String?);

  static ({String sha, List<String> staged})? commit(Map<String, dynamic> saved) {
    if (saved.isEmpty) return null;
    final sha = saved['sha'] as String;
    final staged = _strings(saved['staged']);
    if (sha.trim().isEmpty || staged.isEmpty) _invalid();
    return (sha: sha, staged: staged);
  }

  static ({bool success, Map<String, dynamic> outputs, String? error}) bash(String step, Map<String, dynamic> saved) {
    final success = saved['success'] as bool;
    final outputs = saved['outputs'] as Map<String, dynamic>;
    validateWorkflowOutputKeys(outputs.keys);
    final error = saved['error'] as String?;
    if (outputs['$step.status'] != (success ? 'success' : 'failed') ||
        outputs['$step.exitCode'] is! int ||
        success != (outputs['$step.exitCode'] == 0) ||
        outputs['$step.tokenCount'] != 0 ||
        (success
            ? error != null || outputs['$step.workdir'] is! String
            : error == null || outputs['$step.error'] != error)) {
      _invalid();
    }
    return (success: success, outputs: outputs, error: error);
  }
}
