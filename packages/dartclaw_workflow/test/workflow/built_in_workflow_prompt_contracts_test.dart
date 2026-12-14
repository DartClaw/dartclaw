// Prompt-minimality contracts for the built-in workflow definitions: skill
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
    const skillsWithoutAutoFlag = {
      'dartclaw-discover-andthen-spec',
      'dartclaw-discover-andthen-plan',
      'dartclaw-propose-improvements',
    };

    test('custom skill prompts are short and automation-safe when present', () {
      for (final file in builtInWorkflows) {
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

    test('feature-level reviews leave lens resolution to andthen:review; per-story reviews narrow it', () {
      final prd = loadBuiltInWorkflow('implement-prd.yaml');
      final story = loadBuiltInWorkflow('implement-story.yaml');
      final planReviewText = allPromptText(flattenedSteps(prd).firstWhere((s) => s.id == 'plan-review'));
      expect(planReviewText, contains('{{context.plan}}'));
      expect(planReviewText, contains('--auto'));

      // A fixed --mode would drop the lenses the full review resolves (outcome, and code/security under `gap`).
      for (final (def, stepId) in [
        (prd, 'plan-review'),
        (prd, 're-review'),
        (story, 'integrated-review'),
        (story, 're-review'),
      ]) {
        expect(
          allPromptText(flattenedSteps(def).firstWhere((s) => s.id == stepId)),
          isNot(contains('--mode')),
          reason: '${def.name}.$stepId',
        );
      }
      // A story review must not run the outcome lens, which judges the whole PRD.
      for (final stepId in ['review-story', 're-review-story']) {
        expect(
          allPromptText(flattenedSteps(prd).firstWhere((s) => s.id == stepId)),
          contains('--mode gap,code,security'),
          reason: stepId,
        );
      }
    });

    test('implement-prd stops on a failed story instead of reviewing a partial plan', () {
      final storyPipeline = flattenedSteps(loadBuiltInWorkflow('implement-prd.yaml'))
          .singleWhere((s) => s.id == 'story-pipeline');
      expect(storyPipeline.onFailure, OnFailurePolicy.fail);
    });

    test('implementation prompts take the verification tier flag from the probe', () {
      for (final (file, spec) in const [
        ('implement-prd.yaml', '{{map.item.spec_path}}'),
        ('implement-prd-inline.yaml', '{{map.item.spec_path}}'),
        ('implement-story.yaml', '{{context.spec_path}}'),
        ('implement-story-inline.yaml', '{{context.spec_path}}'),
      ]) {
        final def = file.endsWith('-inline.yaml') ? loadInlineWorkflow(file) : loadBuiltInWorkflow(file);
        final implement = flattenedSteps(def).singleWhere((step) => step.id == 'implement');
        expect(implement.skill, 'andthen:exec-plan', reason: file);
        expect(
          allPromptText(implement).trim(),
          '--auto {{context.check_full_tier}} $spec',
          reason: '$file preserves the FIS argument and its verification scope',
        );
      }
    });

    test('all shipped and inline workflows use the installed review skill', () {
      final definitions = <String, WorkflowDefinition>{
        for (final file in builtInWorkflows) file: loadBuiltInWorkflow(file),
        for (final file in const [
          'implement-story-inline.yaml',
          'implement-prd-inline.yaml',
          'review-and-remediate-inline.yaml',
        ])
          file: loadInlineWorkflow(file),
      };
      for (final entry in definitions.entries) {
        for (final step in flattenedSteps(entry.value)) {
          if (step.id.endsWith('architecture-review')) {
            expect(step.skill, 'andthen:architecture', reason: '${entry.key} → ${step.id}');
          } else if (step.id.endsWith('review')) {
            expect(step.skill, 'andthen:review', reason: '${entry.key} → ${step.id}');
          }
        }
      }
    });

    test('review and architecture-review steps pin reports to the host-owned step artifacts dir', () {
      var checked = 0;
      for (final file in builtInWorkflows) {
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

    test('implement-prd: per-story result output classifies sibling failures as non-blocking', () {
      // Regression for #4 (2026-04-24 log): S02 implement returned needsInput
      // when scoped tests passed but the full suite was red on the sibling
      // S01 behavior. Keep the classification in the output contract rather
      // than a long step prompt.
      final def = loadBuiltInWorkflow('implement-prd.yaml');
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

    test('implement-prd: plan outputs describe JSON-first plan artifacts', () {
      final def = loadBuiltInWorkflow('implement-prd.yaml');
      final discover = flattenedSteps(def).firstWhere((s) => s.id == 'discover-plan-state');
      final plan = flattenedSteps(def).firstWhere((s) => s.id == 'plan');

      for (final output in [discover.outputs!['plan']!, plan.outputs!['plan']!]) {
        final description = effectiveDescription(output) ?? '';
        expect(description, contains('plan.json'));
        expect(description, contains('plan.md'));
      }

      for (final step in [discover, plan]) {
        final resolver =
            outputResolverFor('technical_research', step.outputs!['technical_research']) as FileSystemOutput;
        expect(resolver.matches('docs/plans/p/.technical-research.md'), isTrue);
      }
    });

    test('migrated path outputs route through canonical presets', () {
      final definitions = <String, WorkflowDefinition>{
        for (final file in builtInWorkflows) file: loadBuiltInWorkflow(file),
        for (final file in inlineWorkflows) file: loadInlineWorkflow(file),
      };

      for (final entry in definitions.entries) {
        final stepsById = {for (final s in flattenedSteps(entry.value)) s.id: s};
        final aggregate = flattenedSteps(entry.value)
            .where((s) => s.taskType == WorkflowTaskType.aggregateReviews)
            .firstOrNull;
        for (final sourceId in aggregate?.aggregateReviews ?? const <String>[]) {
          final output = stepsById[sourceId]!.outputs!['$sourceId.review_report_path']!;
          expect(output.format, OutputFormat.path, reason: '${entry.key} → $sourceId output format');
          expect(output.presetName, 'review_report_path', reason: '${entry.key} → $sourceId uses canonical preset');
          expect(effectiveDescription(output), contains('project-root-relative'), reason: entry.key);
        }
      }

      for (final file in ['implement-story.yaml', 'implement-story-inline.yaml']) {
        final def = file.endsWith('-inline.yaml') ? loadInlineWorkflow(file) : loadBuiltInWorkflow(file);
        final detect = flattenedSteps(def).firstWhere((step) => step.id == 'detect-spec-input');
        final output = detect.outputs!['spec_path']!;
        expect(output.format, OutputFormat.path, reason: '$file → detect-spec-input.spec_path');
        expect(output.presetName, isNull, reason: '$file → detect-spec-input uses inline output shape');
        expect(
          output.inlineSchema?.containsKey('minLength'),
          isFalse,
          reason: '$file → classifier permits pending emptiness',
        );
      }
    });
  });
}
