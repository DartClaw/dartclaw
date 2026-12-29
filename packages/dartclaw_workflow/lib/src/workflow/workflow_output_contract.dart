/// Shared constants and helpers for the structured execution-envelope output
/// protocol and the `<step-outcome>` tag.
///
/// The agent-facing prompt (see [PromptAugmenter]) and the server-side parser
/// (see [ContextExtractor]) must agree on the exact spelling. Both sides import
/// from this file to avoid silent drift.
library;

import 'dart:convert';

import 'workflow_publish_choice.dart' show reservedPublishOutputKeys;

/// Top-level key carrying declared domain outputs in the structured execution
/// envelope. Reserved as a declared-output key name (see the output-schema
/// validation rules) so a step cannot collide with the envelope shape.
const String executionEnvelopeOutputsKey = 'outputs';

/// Top-level key carrying engine-owned semantic step outcome in the execution
/// envelope. Reserved as a declared-output key name.
const String executionEnvelopeStepOutcomeKey = 'step_outcome';

/// Host-written key of the pending execution-surface hold; read it from the top
/// level of `WorkflowRun.contextJson`, never from its `data` map.
const workflowExecutionSurfaceHoldKey = '_workflow.git.execution_surface_hold';
const workflowApprovedCandidateKey = '_workflow.git.approved_candidate';

/// Run-context key of the commit the branch that holds the run's work pointed at when the run completed or failed.
const workflowFinalRevisionKey = 'git.final_revision';

/// Run-context key of the branch [workflowFinalRevisionKey] was read from, when the run records no `publish.branch` and
/// the branch holds commits the run's `BRANCH` lacks.
const workflowFinalBranchKey = 'git.final_branch';

/// Output names reserved for the envelope and for what the host records: approval state, publish choice, final revision.
const Set<String> reservedEnvelopeOutputKeys = {
  executionEnvelopeOutputsKey,
  executionEnvelopeStepOutcomeKey,
  workflowExecutionSurfaceHoldKey,
  workflowApprovedCandidateKey,
  workflowFinalRevisionKey,
  workflowFinalBranchKey,
  ...reservedPublishOutputKeys,
};

class ReservedWorkflowOutput implements Exception {
  final String key;
  const new(this.key);
  @override
  String toString() => 'Step output "$key" is reserved by the host';
}

void validateWorkflowOutputKeys(Iterable<String> keys) {
  for (final key in keys) {
    if (reservedEnvelopeOutputKeys.contains(key)) throw ReservedWorkflowOutput(key);
  }
}

/// Host-stamped marker key recording the execution-envelope schema version on a
/// persisted `structuredOutput` payload.
///
/// The host injects this after receiving the finalizer envelope so envelope and
/// legacy flat payloads are discriminated deterministically — never by
/// shape-sniffing top-level keys, which stay stable across pre-upgrade rows and
/// resumed mid-run tasks. Absent from the strict schema sent to the provider.
const String executionEnvelopeMarkerKey = '_envelopeVersion';

/// Current execution-envelope schema version.
const int executionEnvelopeVersion = 1;

/// Whether [payload] is a host-stamped execution envelope (marker-discriminated,
/// never shape-sniffed).
bool isExecutionEnvelope(Map<String, dynamic>? payload) =>
    payload != null && payload[executionEnvelopeMarkerKey] is int;

/// The declared domain-output keys carried under an execution-envelope
/// [schema]'s `outputs` object, in declaration order.
List<String> executionEnvelopeDeclaredOutputKeys(Map<String, dynamic>? schema) {
  final properties = schema?['properties'];
  if (properties is! Map) return const <String>[];
  final outputs = properties[executionEnvelopeOutputsKey];
  if (outputs is! Map) return const <String>[];
  final outputProperties = outputs['properties'];
  if (outputProperties is! Map) return const <String>[];
  return outputProperties.keys.map((key) => key.toString()).toList(growable: false);
}

/// Tag name used to delimit step outcome metadata in the final assistant message.
const String stepOutcomeTag = 'step-outcome';

const String stepOutcomeOpen = '<$stepOutcomeTag>';

const String stepOutcomeClose = '</$stepOutcomeTag>';

/// Matches the `<step-outcome>...</step-outcome>` block and captures its inner
/// JSON payload in group 1.
final RegExp stepOutcomeRegExp = RegExp('$stepOutcomeOpen\\s*([\\s\\S]*?)\\s*$stepOutcomeClose');

class StepOutcomePayload {
  final String outcome;
  final String reason;

  const new({required this.outcome, required this.reason});
}

/// Parses the last well-formed `<step-outcome>` payload from [message].
///
/// Returns null when the tag is absent, malformed, or contains an outcome
/// outside the supported protocol values.
StepOutcomePayload? parseStepOutcomePayload(String message) {
  final matches = stepOutcomeRegExp.allMatches(message).toList(growable: false);
  for (final match in matches.reversed) {
    final rawJson = match.group(1);
    if (rawJson == null) continue;
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) continue;
      final outcome = decoded['outcome']?.toString();
      if (outcome != 'succeeded' && outcome != 'failed' && outcome != 'needsInput') {
        continue;
      }
      final reason = decoded['reason']?.toString() ?? '';
      return StepOutcomePayload(outcome: outcome!, reason: reason);
    } catch (_) {
      continue; // Malformed step-outcome JSON line — skip and try the next candidate.
    }
  }
  return null;
}
