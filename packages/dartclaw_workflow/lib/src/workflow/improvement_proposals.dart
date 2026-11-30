import 'schema_presets.dart' show improvementProposalsPreset;
import 'step_config_policy.dart' show stepEmitsImprovementProposals;
import 'workflow_context.dart';
import 'workflow_definition.dart';
import 'workflow_run.dart';

/// Private run-context key holding the improvement report the host returned when the run completed.
///
/// Private so it never reaches prompt templating and survives every later write that spreads
/// `privateContextEntries`.
const workflowImprovementContextKey = '_improvement';

/// Hands a completing improvement run's proposals to the host, which decides, stores and publishes them, and returns
/// the run report to store under [workflowImprovementContextKey].
///
/// A throw fails the run; nothing is stored under the key then.
typedef WorkflowRecordImprovementProposals = Future<Map<String, Object?>> Function(
  WorkflowRun run,
  List<Map<String, Object?>> proposals,
);

/// Whether [definition] declares an `improvement_proposals` output, so its completion hands proposals to the host.
bool definitionRecordsImprovementProposals(WorkflowDefinition definition) =>
    definition.steps.any(stepEmitsImprovementProposals);

/// The proposal entries every `improvement_proposals` output of [definition] holds in [context], in step order.
///
/// The value was validated strictly against the preset's schema in the step's finalizer envelope, so only its
/// `proposals` list is read here; an output the step never produced contributes nothing.
List<Map<String, Object?>> collectImprovementProposals(WorkflowDefinition definition, WorkflowContext context) => [
  for (final step in definition.steps)
    for (final MapEntry(:key, :value) in (step.outputs ?? const <String, OutputConfig>{}).entries)
      if (value.presetName == improvementProposalsPreset.name)
        if (context[key] case {'proposals': final List<Object?> proposals})
          for (final proposal in proposals)
            if (proposal is Map) proposal.cast<String, Object?>(),
];

/// The improvement report [run] stored on completion, or `null` when it stored none.
///
/// The one reader of [workflowImprovementContextKey]: the run API and the CLI's JSON carry it as stored.
Map<String, Object?>? workflowImprovementReport(WorkflowRun run) =>
    switch (run.contextJson[workflowImprovementContextKey]) {
      final Map<Object?, Object?> report => report.cast<String, Object?>(),
      _ => null,
    };
