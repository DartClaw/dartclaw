// Prompt-minimality contracts for the shipped workflow definitions: skill
// steps carry compact invocation hints (flags, input refs), not instruction
// blocks. Split out of built_in_workflow_contracts_test.dart.
library;

import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:test/test.dart';

import '_support/built_in_workflow_definitions.dart';

void main() {
  group('Prompt minimality – built-in skill steps use compact invocation hints', () {
    // Skills that don't currently expose an `--auto` flag (and therefore can't
    // opt into automation-safe execution via the prompt). Keep this list tight
    // – the moment a skill grows an `--auto` flag, drop it from here so the
    // contract assertion starts enforcing automation-safety on it.
    const skillsWithoutAutoFlag = {'dartclaw:discover-andthen-plan', 'dartclaw:propose-improvements'};

    test('custom skill prompts are short and automation-safe when present', () {
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          final text = allPromptText(step).trim();
          if (text.isEmpty) continue;

          // bash prompts are shell commands and approval prompts are human
          // messages – both legitimately prose, so guard only skill steps.
          if (step.skill == null) continue;

          final key = '$file::${step.id}';
          // Coarse blob-backstop, not a ruler: an inputs-only prompt is ≈220,
          // a pasted instruction paragraph 400+. Discipline is the real guard
          // (dartclaw_workflow/AGENTS.md § Conventions).
          expect(text.length, lessThanOrEqualTo(280), reason: '$key prompt should stay a compact routing hint');
          if (!skillsWithoutAutoFlag.contains(step.skill)) {
            expect(text, contains('--auto'), reason: '$key prompt should opt into automation-safe skill execution');
          }
          expect(text, isNot(contains('Use the ')), reason: '$key should not repeat generic skill-selection prose');
          expect(text, isNot(contains('When the ')), reason: '$key should avoid long behavioral instruction prose');
        }
      }
    });

    test('implement-plan reviews leave lens resolution to andthen:review', () {
      final steps = {for (final step in flattenedSteps(loadBuiltInWorkflow('implement-plan.yaml'))) step.id: step};
      for (final stepId in const ['plan-review', 're-review']) {
        final text = allPromptText(steps[stepId]!);
        expect(text, contains('--auto'), reason: stepId);
        // A fixed --mode would drop the lenses the full review resolves (outcome, and code/security under `gap`).
        expect(text, isNot(contains('--mode')), reason: stepId);
      }
    });

    test('implement-plan stops on a failed story instead of reviewing a partial plan', () {
      final storyPipeline = flattenedSteps(loadBuiltInWorkflow('implement-plan.yaml'))
          .singleWhere((s) => s.id == 'story-pipeline');
      expect(storyPipeline.onFailure, OnFailurePolicy.fail);
    });

    test('the implementation prompt takes the verification tier flag from the probe', () {
      final implement = loadBuiltInWorkflow('implement-plan.yaml').steps.singleWhere((step) => step.id == 'implement');
      expect(implement.skill, 'andthen:exec-plan');
      expect(allPromptText(implement).trim(), '--auto {{context.check_full_tier}} {{map.item.spec_path}}');
    });

    test('all shipped workflows use the installed review skill', () {
      for (final file in shippedWorkflows) {
        for (final step in flattenedSteps(loadBuiltInWorkflow(file))) {
          if (step.id.endsWith('architecture-review')) {
            expect(step.skill, 'andthen:architecture', reason: '$file → ${step.id}');
          } else if (step.id.endsWith('review')) {
            expect(step.skill, 'andthen:review', reason: '$file → ${step.id}');
          }
        }
      }
    });

    test('review and architecture-review steps pin reports to the host-owned step artifacts dir', () {
      var checked = 0;
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(
          def,
        ).where((s) => s.skill == 'andthen:review' || s.skill == 'andthen:architecture')) {
          checked++;
          expect(
            allPromptText(step),
            contains('--output-dir "\$DARTCLAW_STEP_ARTIFACTS_DIR"'),
            reason: '$file → "${step.id}" should avoid heuristic review report placement',
          );
        }
      }
      expect(checked, greaterThan(0), reason: 'built-ins must include andthen:review steps');
    });

    test('implement-plan: per-story result output classifies sibling failures as non-blocking', () {
      // Regression for #4 (2026-04-24 log): S02 implement returned needsInput
      // when scoped tests passed but the full suite was red on the sibling
      // S01 behavior. Keep the classification in the output contract rather
      // than a long step prompt.
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final implement = flattenedSteps(def).firstWhere((s) => s.id == 'implement');
      final output = implement.outputs!['story_result']!;
      expect(output.presetName, 'narrative_text');
      expect(outputResolverFor('story_result', output), isA<InlineOutput>());

      final rendered = SkillPromptBuilder.formatContextSummary(
        {'story_result': 'ok'},
        outputConfigs: {'story_result': output},
      );
      expect(rendered, contains('unrelated sibling or baseline failures are non-blocking'));
    });
  });
}
