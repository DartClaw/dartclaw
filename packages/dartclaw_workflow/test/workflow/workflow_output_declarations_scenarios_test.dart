// Acceptance-scenario coverage for the "Workflow Output Declarations and
// Contract Hygiene" story (S01–S05). Complements the invariant assertions in
// built_in_workflow_contracts_test.dart with behavior-level proofs that the
// generic-preset conversions and re-review target fix preserve resolution,
// envelope, and prompt-framing behavior.
library;

import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/src/workflow/execution_envelope_schema.dart' show buildExecutionEnvelopeSchema;
import 'package:test/test.dart';

import '_support/built_in_workflow_definitions.dart';

/// The declared-output subobject of an execution envelope schema.
Map<String, dynamic> _envelopeOutputs(Map<String, dynamic> envelope) =>
    ((envelope['properties'] as Map)['outputs'] as Map)['properties'] as Map<String, dynamic>;

void main() {
  group('S01 – schema: narrative_text keeps inline resolution', () {
    // Object form: schema: narrative_text + inline description (no resolver, no
    // inline schema). Parsed from a one-off definition mirroring the shipped
    // conversion.
    const yaml = '''
name: s01-probe
description: probe
steps:
  - id: emit
    name: Emit
    skill: andthen:review
    prompt: "--auto"
    outputs:
      remediation_summary:
        schema: narrative_text
        description: Summary of what was changed during this remediation pass.
''';

    final def = WorkflowDefinitionParser().parse(yaml);
    final config = def.steps.single.outputs!['remediation_summary']!;

    test('resolves InlineOutput', () {
      expect(outputResolverFor('remediation_summary', config), isA<InlineOutput>());
    });

    test('joins the strict structured-output envelope as a string field', () {
      final envelope = buildExecutionEnvelopeSchema(def.steps.single, def.steps.single.outputs)!;
      final outputs = (envelope['properties'] as Map)['outputs'] as Map;
      expect((outputs['required'] as List), contains('remediation_summary'));
      expect(_envelopeOutputs(envelope)['remediation_summary'], containsPair('type', 'string'));
    });

    test('the finalizer prompt renders the inline description', () {
      final envelope = buildExecutionEnvelopeSchema(def.steps.single, def.steps.single.outputs)!;
      expect(buildFinalizerPrompt(envelope), contains('Summary of what was changed during this remediation pass.'));
      expect(PromptAugmenter.effectiveDescription(config), 'Summary of what was changed during this remediation pass.');
    });

    test('round-trips through toJson/fromJson', () {
      final restored = OutputConfig.fromJson(config.toJson());
      expect(restored.presetName, 'narrative_text');
      expect(restored.format, OutputFormat.text);
      expect(restored.description, config.description);
      expect(outputResolverFor('remediation_summary', restored), isA<InlineOutput>());
    });
  });

  test('S03 – the prd and plan presets are gone from the registry', () {
    expect(schemaPresets.containsKey('prd_path'), isFalse);
    expect(schemaPresets.containsKey('plan_path'), isFalse);
  });

  test('S04 – implement declares no story_specs input, so no <story_specs> is auto-framed', () {
    final implement = loadBuiltInWorkflow('implement-plan.yaml').steps.singleWhere((s) => s.id == 'implement');
    expect(implement.inputs, isNot(contains('story_specs')));
    final framed = SkillPromptBuilder.appendAutoFramedContext(
      '--auto {{map.item.spec_path}}',
      inputs: implement.inputs,
      resolvedValues: const {'story_specs': 'STORY LIST'},
      templatePrompt: '--auto {{map.item.spec_path}}',
    );
    expect(framed, isNot(contains('<story_specs>')));
  });

  group('S05 – code-review re-review reconstructs the original review scope', () {
    final def = loadBuiltInWorkflow('code-review.yaml');
    final reReview = def.steps.singleWhere((s) => s.id == 're-review');
    final prompt = reReview.prompts!.join('\n');

    test('interpolates the same target framing as review-code, on the branch that holds the fixes', () {
      for (final ref in const [
        '{{TARGET}}',
        'branch={{context.remediate.branch}}',
        '{{PR_NUMBER}}',
        '{{BASE_BRANCH}}',
      ]) {
        expect(prompt, contains(ref), reason: ref);
      }
    });

    test('carries no --mode flag (matches review-code)', () {
      expect(prompt, isNot(contains('--mode')));
    });

    test('auto-frames <remediation_summary> as supporting context', () {
      expect(reReview.inputs, contains('remediation_summary'));
      expect(prompt, isNot(contains('{{context.remediation_summary}}')));
      final framed = SkillPromptBuilder.appendAutoFramedContext(
        prompt,
        inputs: reReview.inputs,
        resolvedValues: const {'remediation_summary': 'PRIOR PASS'},
        templatePrompt: prompt,
      );
      expect(framed, contains('<remediation_summary>'));
    });

    test('code-review declares no remediation_result output', () {
      for (final step in def.steps) {
        expect(step.outputs?.containsKey('remediation_result') ?? false, isFalse, reason: step.id);
      }
    });
  });
}
