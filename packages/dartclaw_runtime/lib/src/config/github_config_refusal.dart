import 'package:dartclaw_kernel/dartclaw_kernel.dart';

/// Refuses an enabled `github` section that could start no workflow.
///
/// A warning would leave a webhook that answers every delivery and starts
/// nothing, so each trigger without a workflow, or the missing trigger list, is
/// named in one [FormatException].
void refuseUnusableGitHubConfig(DartclawConfig config) {
  // Absent, or kept as raw data after a parse failure, which already warned.
  if (config.extensions['github'] case final GitHubWebhookConfig github when github.enabled) {
    final problems = [
      if (github.triggers.isEmpty)
        'github.triggers: required while github.enabled is true. Add a trigger that names the workflow to start.',
      for (final (index, trigger) in github.triggers.indexed)
        if (trigger.workflow.isEmpty)
          'github.triggers[$index].workflow: required. Set it to the name of the workflow to start.',
    ];
    if (problems.isNotEmpty) {
      throw FormatException('Invalid GitHub configuration:\n${problems.map((problem) => '  $problem').join('\n')}');
    }
  }
}
