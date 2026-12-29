// Systematic prompt and structural contract suite for the shipped workflow
// definitions: the built-in implement-plan and the starting points code-review
// and propose-improvements.
//
// These tests are invariants – they assert properties that must hold for every
// future edit to the YAML definitions. Breaking one of them means either the
// contract has genuinely changed (update the test) or the definition drifted
// in a way that would only be noticed 30+ minutes into an E2E run.
//
// Contract categories:
//  * Structural: every workflow has expected shape (entry/exit steps, loop
//    bounds, skill presence, etc.)
//  * State tracking: built-in authoring workflows do not add a separate
//    `update-state` step; agents may update state docs during authored work.
//  * Tool permissions: structured review steps are read-only, file-backed
//    review steps may write their report artifact, implement/remediate may
//    write, discovery/classification steps are read-only.
//  * Prompt minimality: step prompts are compact invocation hints that name
//    the skill input and automation flags, not long instruction blocks
//    (contracts in built_in_workflow_prompt_contracts_test.dart).
//  * Variable passthrough: authored input variables (FEATURE/TARGET) leak
//    into at most the steps that need them.
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:dartclaw_workflow/src/workflow/execution_envelope_schema.dart'
    show buildExecutionEnvelopeSchema, modelDerivedFinalizerKeys, stepNeedsFinalizer;
import 'package:dartclaw_workflow/src/workflow/workflow_template_engine.dart' show WorkflowTemplateEngine;
import 'package:test/test.dart';

import '_support/built_in_workflow_definitions.dart';
import '_support/workflow_test_paths.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

Map<String, WorkflowDefinition> _shippedDefinitions() => {
  for (final file in shippedWorkflows) file: loadBuiltInWorkflow(file),
};

const _checkProbe = 'check-gate-probe';

/// A node as text, so one list literal pins a definition's order and nesting.
String _nodeShape(WorkflowNode node) => switch (node) {
  ParallelGroupNode(:final stepIds) => stepIds.join(' || '),
  LoopNode(:final loopId, :final stepIds) => '$loopId(${stepIds.join(', ')})',
  ForeachNode(:final stepId, :final childStepIds) => '$stepId(${childStepIds.join(', ')})',
  _ => node.stepIds.single,
};

/// Returns a review step's single review-report path output entry, or null.
///
/// Review steps declare exactly one `format: path` output backed by the
/// canonical `review_report_path` preset – the report artifact. Keyed
/// generically (not by literal name) so the lookup survives the step-prefixed
/// output-key convention (`<stepId>.review_report_path`).
MapEntry<String, OutputConfig>? _reviewReportPathOutput(WorkflowStep step) {
  final entries = (step.outputs ?? const <String, OutputConfig>{}).entries
      .where((e) => e.value.format == OutputFormat.path && e.value.presetName == 'review_report_path')
      .toList();
  return entries.length == 1 ? entries.single : null;
}

/// Returns the declared input / workflowVariable keys whose value is already
/// interpolated in [promptText], making the declaration a redundant no-op.
///
/// Mirrors `SkillPromptBuilder.appendAutoFramedContext` Detection B: a
/// referenced key is NOT auto-framed, so declaring it as an input
/// (`{{context.key}}`) or workflowVariable (`{{KEY}}`) adds nothing. The `.`→`_`
/// tag-normalized form is accepted too, matching the auto-framer's tolerance.
///
/// The auto-framer keys Detection B on `step.prompts.first`, while [promptText]
/// here is the full concatenated prompt (`_allPromptText`). The two coincide for
/// every current built-in skill step (all single-prompt); a future multi-prompt
/// skill step declaring an input referenced only in a later prompt would trip
/// this rule (a loud false positive), not silently pass — scan `prompts.first`
/// if that case ever ships.
Set<String> _redundantlyDeclaredKeys({
  required String promptText,
  required List<String> inputs,
  required List<String> variables,
}) {
  bool referenced(String key, {required bool isContextInput}) {
    final tag = key.replaceAll('.', '_');
    for (final candidate in {key, tag}) {
      final pattern = isContextInput ? 'context.$candidate' : candidate;
      if (RegExp('\\{\\{\\s*${RegExp.escape(pattern)}\\s*\\}\\}').hasMatch(promptText)) return true;
    }
    return false;
  }

  return {
    for (final key in inputs)
      if (referenced(key, isContextInput: true)) key,
    for (final key in variables)
      if (referenced(key, isContextInput: false)) key,
  };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  group('Built-in workflow structural invariants', () {
    test('all shipped definitions parse cleanly', () {
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        expect(def.name, isNotEmpty, reason: '$file must declare a name');
        expect(def.steps, isNotEmpty, reason: '$file must declare at least one step');
        final report = WorkflowDefinitionValidator().validate(def);
        expect(report.errors, isEmpty, reason: '$file must load without validation errors');
        expect(report.warnings, isEmpty, reason: '$file must load without validation warnings');
      }
    });

    test('every agent step declares a skill', () {
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          if (step.taskType != WorkflowTaskType.agent) continue;
          expect(step.skill, isNotNull, reason: '$file → step "${step.id}" is type=agent but has no skill:');
          expect(step.skill, isNotEmpty, reason: '$file → step "${step.id}" skill is empty');
        }
      }
    });

    test('every loop declares a bounded maxIterations', () {
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final loop in def.loops) {
          expect(
            loop.maxIterations,
            greaterThan(0),
            reason: '$file → loop "${loop.id}" must declare a positive maxIterations',
          );
          expect(
            loop.maxIterations,
            lessThanOrEqualTo(10),
            reason: '$file → loop "${loop.id}" maxIterations should stay bounded; tighten if larger',
          );
        }
      }
    });

    test('check gates use fixed timeouts and pinned triage', () {
      for (final (file, tiers) in const [
        ('implement-plan.yaml', {'fast': 1800, 'full': 7200}),
        ('code-review.yaml', {'full': 7200}),
      ]) {
        final definition = loadBuiltInWorkflow(file);
        final steps = {for (final step in flattenedSteps(definition)) step.id: step};
        for (final MapEntry(key: tier, value: seconds) in tiers.entries) {
          expect(steps['$tier-check']?.timeoutSeconds, seconds, reason: '$file $tier check');
          expect(steps['$tier-check-recheck']?.timeoutSeconds, seconds, reason: '$file $tier recheck');
          expect(steps['$tier-check-triage']?.skill, 'andthen:triage', reason: '$file $tier triage');
          final repairGate = '$tier-check.exitCode != -1 && $tier-check-recheck.exitCode != -1';
          expect(steps['$tier-check-triage']?.entryGate, repairGate, reason: '$file $tier triage guard');
          expect(steps['$tier-check-recheck']?.entryGate, repairGate, reason: '$file $tier recheck guard');
        }
        for (final step in steps.values.where((step) => step.skill == 'andthen:triage')) {
          expect(step.onFailure, OnFailurePolicy.fail, reason: '$file ${step.id} retry policy');
          expect(step.maxRetries, isNull, reason: '$file ${step.id} retry budget');
        }
      }
    });

    test('implementation check probes fail the workflow on errors', () {
      final probe = loadBuiltInWorkflow('implement-plan.yaml').steps.singleWhere((step) => step.id == _checkProbe);
      expect(probe.onError ?? OnErrorPolicy.fail, OnErrorPolicy.fail);
    });

    test('built-in workflows do not include a separate update-state step', () {
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        expect(
          flattenedSteps(def).map((s) => s.id),
          isNot(contains('update-state')),
          reason:
              '$file should let authoring/remediation steps update state docs as needed instead of dispatching a final update-state task',
        );
      }
    });

    test('implement-plan runs discovery, the story pipeline, the plan-level tail and ship, and nothing else', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      expect(def.nodes.map(_nodeShape), [
        'discover-plan-state',
        'check-gate-probe',
        'story-pipeline(implement, fast-check, fast-check-fix-loop)',
        'plan-review || architecture-review',
        'remediation-loop(remediate, remediate-architecture, re-review, re-architecture-review)',
        'full-check',
        'full-check-fix-loop(full-check-triage, full-check-recheck)',
        'ship',
      ]);
      expect(def.loops.singleWhere((loop) => loop.id == 'fast-check-fix-loop').steps, [
        'fast-check-triage',
        'fast-check-recheck',
      ]);
      expect(def.steps.first.skill, 'dartclaw:discover-andthen-plan');
      expect(def.steps.singleWhere((step) => step.id == 'story-pipeline').mapOver, 'story_specs');
      expect(def.steps.singleWhere((step) => step.id == 'implement').skill, 'andthen:exec-plan');

      // The plan is an input: no step authors one or holds for its approval.
      expect(def.steps.where((step) => step.skill == 'andthen:plan'), isEmpty);
      expect(def.steps.where((step) => step.taskType == WorkflowTaskType.approval), isEmpty);
      expect(
        def.variables.keys,
        unorderedEquals(['FEATURE', 'PROJECT', 'BRANCH', 'BASE_BRANCH', 'MAX_PARALLEL', 'PUBLISH']),
      );
      expect(def.variables['FEATURE']?.required, isTrue);
      expect(def.variables['MAX_PARALLEL']?.defaultValue, '2');
    });

    test('implement-plan discovery declares the plan, the PRD, the stories, the scope and the review target', () {
      final discover = loadBuiltInWorkflow('implement-plan.yaml').steps.first;
      expect(discover.outputKeys, unorderedEquals(['plan', 'prd', 'story_specs', 'run_scope', 'review_target']));

      final outputs = discover.outputs!;
      expect(outputs['story_specs']!.presetName, 'story_specs');
      expect(outputs['run_scope']!.inlineSchema, {
        'type': 'string',
        'enum': ['plan', 'story'],
      });
      for (final key in const ['plan', 'review_target']) {
        expect(outputs[key]!.format, OutputFormat.path, reason: key);
        expect(outputs[key]!.description, startsWith('Required'), reason: key);
        expect(outputs[key]!.inlineSchema, {'type': 'string', 'minLength': 1}, reason: key);
      }
      expect(outputs['prd']!.format, OutputFormat.path);
      expect(outputs['prd']!.hasSchema, isFalse, reason: 'a plan may have no PRD');
      expect(outputs['prd']!.description, isNot(startsWith('Required')), reason: 'a plan may have no PRD');
    });

    test('implement-plan reviews judge the review target and ship closes out the plan', () {
      final steps = {for (final step in flattenedSteps(loadBuiltInWorkflow('implement-plan.yaml'))) step.id: step};
      final reviews = steps.values.where((step) => step.id.contains('review')).toList();
      expect(reviews.map((step) => step.id), [
        'plan-review',
        'architecture-review',
        're-review',
        're-architecture-review',
      ]);
      for (final review in reviews) {
        expect(allPromptText(review), contains('{{context.review_target}}'), reason: review.id);
        expect(allPromptText(review), isNot(contains('{{context.plan}}')), reason: review.id);
      }
      expect(allPromptText(steps['ship']!).trim(), endsWith('{{context.plan}} PR base: {{BASE_BRANCH}}'));
    });

    test('code-review begins with its review and leaves project navigation to the skill', () {
      final def = loadBuiltInWorkflow('code-review.yaml');
      expect(def.steps.first.id, 'review-code');
      expect(flattenedSteps(def).map((s) => s.id), isNot(contains('discover-project')));
    });

    test('implement-plan ends on an unattended ship whose pull request publish opens', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final ship = def.steps.last;
      expect(ship.id, 'ship');
      expect(ship.skill, 'andthen:ship');
      // --auto: no push question; --no-push: publish, not ship, pushes the reviewed candidate and opens the PR from
      // the pull-request.json handoff ship writes into the step's artifacts dir.
      expect(allPromptText(ship), startsWith('--auto --no-push --output-dir "\$DARTCLAW_STEP_ARTIFACTS_DIR"'));
      expect(def.gitStrategy?.publish, isTrue);
      expect(def.gitStrategy?.publishPullRequest, 'pull_request');
      final output = ship.outputs!['pull_request']!;
      expect(output.format, OutputFormat.path);
      expect((output.resolverOverride as FileSystemOutput?)?.pathPattern, 'pull-request.json');
      expect(
        ship.inputs,
        containsAll(['architecture-review.review_report_path', 'plan-review.review_report_path']),
        reason: 'ship reads both reviews\' latest reports',
      );
    });

    test('implement-plan declares its pull-request base and ship requests it', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final base = def.variables['BASE_BRANCH']!;
      expect(base.required, isFalse);
      expect(base.defaultValue, '');
      expect(allPromptText(def.steps.last), contains('PR base: {{BASE_BRANCH}}'));
    });

    test('implement-plan declares its publish choice', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final publish = def.variables['PUBLISH']!;
      expect(publish.required, isFalse);
      expect(publish.defaultValue, 'auto');
      expect(
        def.toJson()['gitStrategy'],
        containsPair('publish', {
          'enabled': true,
          'pullRequest': 'pull_request',
          'when':
              'PUBLISH == true || PUBLISH == auto && run_scope == plan || '
              'PUBLISH == auto && publish.local_ending == unavailable',
        }),
      );
      expect(def.steps.singleWhere((step) => step.id == 'ship').entryGate, 'publish.choice == publish');
    });

    test('implement-plan pushes at its review cap and has the host record what each review read', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final steps = {for (final step in flattenedSteps(def)) step.id: step};

      expect({
        for (final loop in def.loops) loop.id: loop.onMaxIterations,
      }, containsPair('remediation-loop', WorkflowLoop.onMaxIterationsFailAndPush));
      final recorded = {
        for (final step in steps.values)
          if (step.outputs?['review.reviewed_revision'] case final output?) step.id: output.source,
      };
      expect(recorded, {
        for (final review in const ['plan-review', 'architecture-review', 're-review', 're-architecture-review'])
          review: OutputConfig.sourceWorktreeHead,
      });
    });

    test('implement-plan runs two scoped reviews, each with its own fix step', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final steps = {for (final s in flattenedSteps(def)) s.id: s};
      expect(steps.values.where((s) => s.taskType == WorkflowTaskType.aggregateReviews), isEmpty);
      final loop = def.loops.singleWhere((l) => l.id == 'remediation-loop');
      expect(loop.entryGate, 'plan-review.gating_findings_count > 0 || architecture-review.gating_findings_count > 0');
      expect(loop.exitGate, 'plan-review.gating_findings_count == 0 && architecture-review.gating_findings_count == 0');
      for (final (review, fix, reReview) in const [
        ('plan-review', 'remediate', 're-review'),
        ('architecture-review', 'remediate-architecture', 're-architecture-review'),
      ]) {
        final keys = ['$review.review_report_path', '$review.findings_count', '$review.gating_findings_count'];
        expect(steps[review]!.outputKeys, containsAll(keys), reason: review);
        expect(steps[reReview]!.outputKeys, containsAll(keys), reason: '$reReview overwrites $review');
        expect(steps[fix]!.entryGate, '$review.gating_findings_count > 0', reason: '$fix gate');
        expect(allPromptText(steps[fix]!).trim(), '--auto {{context.$review.review_report_path}}', reason: fix);
      }
      expect(steps['architecture-review']!.skill, 'andthen:architecture');
      expect(allPromptText(steps['architecture-review']!), startsWith('--mode review --auto'));
    });
  });

  group('propose-improvements is propose-only by construction', () {
    test('publish is off and the one agent step reads only through file_read and improvement_signals', () {
      final def = loadBuiltInWorkflow('propose-improvements.yaml');
      expect(def.gitStrategy?.publish, isFalse);
      expect(def.gitStrategy?.integrationBranch, isFalse);
      expect(def.project, '{{PROJECT}}');
      expect(def.variables['PROJECT']?.required, isTrue);
      expect(def.variables['SINCE']?.required, isFalse);
      expect(def.variables['UNTIL']?.required, isFalse);
      final step = def.steps.single;
      expect(step.id, 'propose');
      expect(step.skill, 'dartclaw:propose-improvements');
      expect(step.allowedTools, unorderedEquals(['file_read', 'improvement_signals']));
      for (final excluded in const ['file_write', 'file_edit', 'shell', 'mcp_call', 'feedback_list']) {
        expect(step.allowedTools, isNot(contains(excluded)), reason: excluded);
      }
      expect(step.outputs?['proposals']?.presetName, 'improvement_proposals');
    });
  });

  group('Tool permissions – review steps match their output contract', () {
    // Structured review steps declare an explicit allowlist with `file_write`
    // absent so step_config_policy.stepIsReadOnly returns true. File-backed
    // review steps need `file_write`; they emit a path to a report artifact
    // that the workflow validates against the task worktree. No built-in review
    // step is currently exempt from this contract.
    const writeableReviewSteps = <String>{};

    test('review steps declare tool access consistent with artifact outputs', () {
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          if (!step.id.contains('review')) continue;
          if (step.taskType == WorkflowTaskType.aggregateReviews) continue;
          if (writeableReviewSteps.contains(step.id)) continue;
          expect(step.allowedTools, isNotNull, reason: '$file → review step "${step.id}" must declare allowedTools');
          final emitsPathArtifact = step.outputs?.values.any((config) => config.format == OutputFormat.path) ?? false;
          if (emitsPathArtifact) {
            expect(
              step.allowedTools,
              contains('file_write'),
              reason: '$file → file-backed review step "${step.id}" must be able to write its report artifact',
            );
          } else {
            expect(
              step.allowedTools,
              isNot(contains('file_write')),
              reason: '$file → structured review step "${step.id}" must stay read-only',
            );
          }
        }
      }
    });

    test('implement / remediate steps may write (file_write allowed when declared)', () {
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          if (step.id != 'implement' && step.id != 'remediate') continue;
          if (step.allowedTools == null) continue; // default tool policy inherits from skill
          expect(
            step.allowedTools,
            contains('file_write'),
            reason: '$file → "${step.id}" declares allowedTools but omits file_write',
          );
        }
      }
    });

    // Regression guard for the standalone edit-grant bug: under one-shot
    // dontAsk the Claude allow-list grants Edit/NotebookEdit only when
    // a step's allowedTools includes file_edit. A mutation step that lists
    // file_write but not file_edit can create files yet silently fails to edit
    // existing ones. So every project-mutating step that grants file_write must
    // also grant file_edit. A step mutates the project when it runs a known
    // mutator skill (exec-plan/implement-fix/triage) or invokes a review
    // with --fix. Re-review steps are read-only re-runs of the original review
    // (no --fix), so they are NOT mutating and hold review-only grants.
    test('mutation steps that grant file_write also grant file_edit', () {
      const mutatorSkills = {'andthen:exec-plan', 'andthen:implement-fix', 'andthen:triage'};
      var checked = 0;
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          final tools = step.allowedTools;
          if (tools == null || !tools.contains('file_write')) continue;
          final mutates =
              mutatorSkills.contains(step.skill) ||
              (step.skill == 'andthen:review' && allPromptText(step).contains('--fix'));
          if (!mutates) continue;
          checked++;
          expect(
            tools,
            contains('file_edit'),
            reason:
                '$file → mutation step "${step.id}" grants file_write but omits file_edit; '
                'existing-file edits would be hard-denied under one-shot dontAsk',
          );
        }
      }
      expect(checked, greaterThan(0), reason: 'built-ins must include file_edit-granting mutation steps');
    });

    test('built-in exec-plan steps permit the Claude reviewer and simplifier subagents', () {
      final step = loadBuiltInWorkflow('implement-plan.yaml').steps
          .singleWhere((step) => step.skill == 'andthen:exec-plan');
      expect(step.allowedTools, contains('claude:Agent'), reason: '${step.id} delegates required reviews');
    });

    test('review steps permit independent Claude passes without granting file edits', () {
      for (final file in reviewingWorkflows) {
        final reviews = flattenedSteps(loadBuiltInWorkflow(file)).where((step) => step.skill == 'andthen:review');
        expect(reviews, isNotEmpty, reason: file);
        for (final step in reviews) {
          expect(step.allowedTools, contains('claude:Agent'), reason: '$file ${step.id} delegates review passes');
          expect(step.allowedTools, isNot(contains('file_edit')), reason: '$file ${step.id} writes reports only');
        }
      }
    });

    test('re-review steps hold review-only grants (no file_edit)', () {
      // A re-review re-runs the original review (no --fix), so it must not carry
      // the file_edit mutation grant.
      var checked = 0;
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          if (!step.id.startsWith('re-review')) continue;
          checked++;
          expect(
            step.allowedTools ?? const <String>[],
            isNot(contains('file_edit')),
            reason: '$file → re-review step "${step.id}" must not grant file_edit',
          );
        }
      }
      expect(checked, greaterThan(0), reason: 'built-ins must include re-review steps');
    });

    test('transient-failure retries are consistent on implement steps', () {
      final implement = loadBuiltInWorkflow('implement-plan.yaml').steps.singleWhere((s) => s.id == 'implement');
      expect(implement.maxRetries, 1, reason: 'implement must retry transient harness failures');
    });

    test('discovery/classification steps are read-only', () {
      final discover = loadBuiltInWorkflow('implement-plan.yaml').steps.first;
      expect(discover.allowedTools, isNotNull);
      expect(
        discover.allowedTools,
        isNot(contains('file_write')),
        reason: 'implement-plan → discover-plan-state must never include file_write',
      );
    });

    test('remediation steps use the installed fix skill with a report path', () {
      // Step id → the context key holding the report it fixes.
      const expectedSteps = <String, Map<String, String>>{
        'implement-plan.yaml': {
          'remediate': 'plan-review.review_report_path',
          'remediate-architecture': 'architecture-review.review_report_path',
        },
        'code-review.yaml': {'remediate': 'review_report_path'},
      };

      for (final entry in expectedSteps.entries) {
        final def = loadBuiltInWorkflow(entry.key);
        final steps = flattenedSteps(def).where((step) => entry.value.containsKey(step.id)).toList();
        expect(
          steps.map((step) => step.id).toSet(),
          entry.value.keys.toSet(),
          reason: '${entry.key} remediation steps',
        );
        for (final step in steps) {
          expect(step.skill, 'andthen:implement-fix', reason: '${entry.key} → "${step.id}" skill');
          expect(allPromptText(step).trim(), '--auto {{context.${entry.value[step.id]}}}', reason: step.id);
        }
      }
    });

    test('remediation steps fail loudly instead of retrying mutating work', () {
      var checked = 0;

      for (final entry in _shippedDefinitions().entries) {
        for (final step in flattenedSteps(entry.value)) {
          if (step.skill != 'andthen:implement-fix') continue;
          checked++;
          expect(step.onFailure, OnFailurePolicy.fail, reason: '${entry.key} → "${step.id}" retry policy');
          expect(step.maxRetries, isNull, reason: '${entry.key} → "${step.id}" retry budget');
        }
      }

      expect(checked, greaterThan(0), reason: 'workflows must include remediation steps');
    });

    test('andthen:review report outputs direct writes into the host-owned step artifacts dir', () {
      var checked = 0;
      for (final file in shippedWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          if (step.skill != 'andthen:review') continue;
          final reportOutput = _reviewReportPathOutput(step);
          if (reportOutput == null) continue;
          checked++;
          expect(
            allPromptText(step),
            contains('--output-dir "\$DARTCLAW_STEP_ARTIFACTS_DIR"'),
            reason: '$file → "${step.id}" must write review reports into the host-owned step artifacts dir',
          );
          final description = effectiveDescription(reportOutput.value) ?? '';
          expect(
            description,
            contains('--output-dir'),
            reason: '$file → "${step.id}" description must keep --output-dir guidance for andthen:review callers',
          );
          expect(
            description,
            matches(RegExp(r'absolute.{0,80}--output-dir', dotAll: true)),
            reason:
                '$file → "${step.id}" description must pair the absolute-path form with --output-dir so andthen:review AUTO_MODE callers get the right contract',
          );
        }
      }
      expect(checked, greaterThan(0), reason: 'built-ins must include file-backed andthen:review steps');
    });

    test('remediation loop gates use gating findings, not total findings', () {
      for (final file in reviewingWorkflows) {
        final def = loadBuiltInWorkflow(file);
        final loop = def.loops.singleWhere((candidate) => candidate.id == 'remediation-loop');
        expect(loop.entryGate, contains('gating_findings_count'), reason: '$file loop entry gate');
        expect(loop.entryGate, isNot(matches(RegExp(r'(^|[^A-Za-z0-9_.-])findings_count\s*>'))));
        expect(loop.exitGate, contains('gating_findings_count'), reason: '$file loop exit gate');
        final remediate = flattenedSteps(def).singleWhere((step) => step.id == 'remediate');
        expect(remediate.entryGate, anyOf(isNull, contains('gating_findings_count')), reason: '$file remediate gate');
      }
    });

    test('built-in review steps declare a gating findings count', () {
      // Counts are no longer derivable from a verdict, so a review step that
      // stops declaring `gating_findings_count` leaves its remediation loop
      // gating on nothing.
      final reviewCountKeys = <String>{};
      for (final file in shippedWorkflows) {
        for (final step in flattenedSteps(loadBuiltInWorkflow(file))) {
          reviewCountKeys.addAll(
            (step.outputs ?? const <String, OutputConfig>{}).entries
                .where((entry) => entry.value.presetName == 'gating_findings_count')
                .map((entry) => entry.key),
          );
        }
      }

      expect(reviewCountKeys, isNotEmpty, reason: 'built-in review steps must declare gating finding counts');
    });

    test('code-review routes check repair to the existing remediation role', () {
      final resolved = const WorkflowDefinitionResolver().resolve(loadBuiltInWorkflow('code-review.yaml'));
      final steps = {for (final step in resolved.steps) step.id: step};
      expect(steps['full-check-triage']!.provider, steps['remediate']!.provider);
      expect(steps['full-check-triage']!.model, steps['remediate']!.model);
    });

    test('all remediation steps resolve to the executor role', () {
      const resolver = WorkflowDefinitionResolver();
      var checked = 0;

      for (final file in shippedWorkflows) {
        final resolved = resolver.resolve(loadBuiltInWorkflow(file));
        for (final step in flattenedSteps(resolved)) {
          if (step.skill != 'andthen:implement-fix') continue;
          checked++;
          expect(step.provider, '@executor', reason: '$file → "${step.id}" should run on @executor');
          expect(step.model, '@executor', reason: '$file → "${step.id}" should use the @executor model');
        }
      }
      expect(checked, greaterThan(0), reason: 'built-ins must include remediation steps');
    });
  });

  group('Variable passthrough – authored inputs reach only the steps that need them', () {
    test('no template-referenced key is redundantly declared as input/workflowVariables', () {
      var checked = 0;
      for (final entry in _shippedDefinitions().entries) {
        for (final step in flattenedSteps(entry.value)) {
          if (step.skill == null) continue;
          checked++;
          final offenders = _redundantlyDeclaredKeys(
            promptText: allPromptText(step),
            inputs: step.inputs,
            variables: step.workflowVariables,
          );
          expect(
            offenders,
            isEmpty,
            reason:
                '${entry.key} → "${step.id}" declares template-referenced key(s) $offenders as input/workflowVariables '
                '(redundant no-op – the value is already interpolated inline)',
          );
        }
      }
      expect(checked, greaterThan(0), reason: 'workflows must include skill steps');

      // Seeded violations: a step that both declares and inline-references a key
      // is flagged (proving the rule is not vacuously true).
      expect(
        _redundantlyDeclaredKeys(promptText: '--auto {{context.spec_path}}', inputs: ['spec_path'], variables: []),
        contains('spec_path'),
      );
      expect(
        _redundantlyDeclaredKeys(promptText: '--auto {{FEATURE}}', inputs: [], variables: ['FEATURE']),
        contains('FEATURE'),
      );
    });

    test('implement-plan: only discover-plan-state opts in to FEATURE', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      for (final step in flattenedSteps(def)) {
        final opts = step.workflowVariables;
        if (step.id == 'discover-plan-state') {
          expect(opts, contains('FEATURE'));
          continue;
        }
        expect(opts, isNot(contains('FEATURE')), reason: 'step "${step.id}" must not opt in to FEATURE');
      }
    });

    test('implement-plan: no non-discovery step references {{FEATURE}} in prompt text', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final engine = WorkflowTemplateEngine();
      for (final step in flattenedSteps(def)) {
        if (step.id == 'discover-plan-state') continue;
        final text = allPromptText(step);
        if (text.isEmpty) continue;
        final refs = engine.extractVariableReferences(text);
        expect(refs, isNot(contains('FEATURE')), reason: 'step "${step.id}" must not reference {{FEATURE}}');
        expect(text, isNot(contains('<FEATURE>')), reason: 'step "${step.id}" must not inline a <FEATURE> block');
      }
    });

    test('code-review: no step opts in to TARGET/BRANCH/PR_NUMBER/BASE_BRANCH (all inline by design)', () {
      // The review steps interpolate these variables inline as the
      // review target framing, so a workflowVariables opt-in would be a redundant
      // no-op (no-op-inputs rule); they are workflow-declared variables, not
      // auto-framed untrusted data.
      final def = loadBuiltInWorkflow('code-review.yaml');
      const reviewInputs = ['TARGET', 'BRANCH', 'PR_NUMBER', 'BASE_BRANCH'];
      for (final step in flattenedSteps(def)) {
        for (final v in reviewInputs) {
          expect(step.workflowVariables, isNot(contains(v)), reason: 'step "${step.id}" must not opt in to $v');
        }
      }
    });
  });

  group('Output schema coherence', () {
    test('new output presets are registered with canonical descriptions', () {
      expect(schemaPresets['gating_findings_count']?.format, OutputFormat.json);
      expect(schemaPresets['findings_count']?.format, OutputFormat.json);
      expect(schemaPresets['review_report_path']?.format, OutputFormat.path);
      expect(schemaPresets['narrative_text']?.format, OutputFormat.text);
      for (final name in const [
        'fis_path',
        'detected_fis_path',
        'spec_source',
        'spec_confidence',
        'story_result',
        'remediation_result',
        'remediation_summary',
        'prd_path',
        'plan_path',
      ]) {
        expect(schemaPresets.containsKey(name), isFalse, reason: name);
      }
    });

    test('built-in workflows exercise generic shorthand presets', () {
      final usedPresetNames = <String>{};
      for (final file in shippedWorkflows) {
        for (final step in flattenedSteps(loadBuiltInWorkflow(file))) {
          usedPresetNames.addAll(
            step.outputs?.values.map((output) => output.presetName).whereType<String>() ?? const [],
          );
        }
      }

      expect(
        usedPresetNames,
        containsAll(['gating_findings_count', 'findings_count', 'review_report_path', 'narrative_text', 'story_specs']),
      );
    });

    test('built-in path outputs infer filesystem resolvers', () {
      // `format: path` + `pathPattern` is now the only way to declare a
      // filesystem resolver, so each path output carries its own selector.
      final discover = loadBuiltInWorkflow('implement-plan.yaml').steps.first;
      const patterns = {'plan': '**/plan.json', 'prd': '**/*.md', 'review_target': '**/*.{json,md}'};
      for (final MapEntry(key: key, value: pattern) in patterns.entries) {
        expect((discover.outputs![key]!.resolverOverride as FileSystemOutput?)?.pathPattern, pattern, reason: key);
      }
    });

    test('built-in YAML does not restate inferable output plumbing', () {
      expect(
        RegExp(
          r'^\s*format:\s*json\s*\n\s*schema:\s*non_negative_integer\s*$',
          multiLine: true,
        ).allMatches(File(shippedWorkflowPath('implement-plan.yaml')).readAsStringSync()),
        isEmpty,
        reason: 'implement-plan should rely on non_negative_integer preset format inference',
      );
    });

    test('every findings_count output uses a structured non-negative integer schema', () {
      for (final definitionEntry in _shippedDefinitions().entries) {
        for (final step in flattenedSteps(definitionEntry.value)) {
          final outputs = step.outputs;
          if (outputs == null) continue;
          for (final outputEntry in outputs.entries) {
            if (!outputEntry.key.endsWith('findings_count')) continue;
            expect(
              outputEntry.value.schema,
              isIn(['non_negative_integer', 'findings_count', 'gating_findings_count']),
              reason:
                  '${definitionEntry.key} → "${step.id}".${outputEntry.key} must use a registered non-negative integer schema',
            );
            expect(
              outputEntry.value.outputMode,
              OutputMode.structured,
              reason:
                  '${definitionEntry.key} → "${step.id}".${outputEntry.key} must preserve strict structured count validation',
            );
          }
        }
      }
    });

    test('discovery steps declare framework-neutral output validation (structured story_specs + format: path)', () {
      // ADR-041: the engine validates discovery output with only declared
      // schema (outputMode: structured) and generic format: path. These
      // declarations are what the un-gated generic validators key on — the
      // bespoke dartclaw-discover-andthen-* validators are no longer wired into
      // the dispatch path. Locking the declarations here keeps the generic path
      // load-bearing.
      final discover = loadBuiltInWorkflow('implement-plan.yaml').steps.first;
      final storySpecs = discover.outputs!['story_specs']!;
      expect(storySpecs.presetName, 'story_specs');
      expect(storySpecs.format, OutputFormat.json);
      expect(storySpecs.outputMode, OutputMode.structured, reason: 'story_specs must be schema-validated');
      expect(storySpecs.hasSchema, isTrue);
      for (final key in const ['prd', 'plan', 'review_target']) {
        expect(discover.outputs![key]!.format, OutputFormat.path, reason: key);
      }
    });

    test('discovery claims every declared output through the envelope, run_scope included', () {
      final discover = loadBuiltInWorkflow('implement-plan.yaml').steps.first;
      expect(stepNeedsFinalizer(discover, discover.outputs), isTrue);
      final covered = modelDerivedFinalizerKeys(discover, discover.outputs);
      expect(covered, unorderedEquals(discover.outputKeys));

      final schema = buildExecutionEnvelopeSchema(discover, discover.outputs)!;
      final required = ((schema['properties'] as Map)['outputs'] as Map)['required'];
      expect(required, containsAll(covered), reason: 'envelope requires every covered key');

      final prompt = const PromptAugmenter().augment(
        'classify',
        outputs: discover.outputs,
        outputKeys: discover.outputKeys,
        finalizerCoveredKeys: covered,
      );
      // The *emission* rides the envelope; the meaning does not. The main turn is told what each key decides – a
      // classifier not told answers from its input alone.
      for (final key in covered) {
        expect(prompt, contains('"$key"'), reason: 'the step states what it must determine');
      }
      expect(prompt, isNot(contains('<workflow-context>')), reason: 'the emission protocol stays with the finalizer');
    });

    // A provider that enforces no schema receives the finalizer prompt and
    // nothing else, so every field host validation requires has to be named in
    // it — including the required fields of an array element, which is what
    // rejected a live run's envelope on `parallel` / `wave` / `phase`.
    test('the finalizer prompt carries the complete root schema and required story fields', () {
      final def = loadBuiltInWorkflow('implement-plan.yaml');
      final discover = flattenedSteps(def).firstWhere((s) => s.id == 'discover-plan-state');
      final schema = buildExecutionEnvelopeSchema(discover, discover.outputs)!;
      final prompt = buildFinalizerPrompt(schema);

      expect(prompt, contains('Return the envelope itself as the root JSON object'));
      expect(prompt, contains('If a structured-output tool is supplied, submit the envelope through that tool'));
      final schemaBlock = RegExp(r'```json\n([\s\S]*?)\n```').firstMatch(prompt);
      expect(schemaBlock, isNotNull, reason: 'the finalizer must receive the root envelope schema as data');
      final supplied = jsonDecode(schemaBlock!.group(1)!) as Map<String, dynamic>;
      expect(supplied, schema, reason: 'prompt and provider validation must describe the same envelope');
      expect(supplied['required'], unorderedEquals(['outputs', 'step_outcome']));
      for (final field in const ['id', 'title', 'phase', 'wave', 'parallel']) {
        expect(prompt, contains(field), reason: 'a required story-spec field the model is never shown otherwise');
      }
    });

    test('every shipped definition\'s model-derived keys equal its envelope required set', () {
      for (final MapEntry(key: file, value: def) in _shippedDefinitions().entries) {
        for (final step in flattenedSteps(def)) {
          final covered = modelDerivedFinalizerKeys(step, step.outputs);
          final schema = buildExecutionEnvelopeSchema(step, step.outputs);
          if (covered.isEmpty) {
            expect(schema, isNull, reason: '$file → "${step.id}" claims nothing');
            continue;
          }
          final required = ((schema!['properties'] as Map)['outputs'] as Map)['required'];
          expect(required, equals(covered), reason: '$file → "${step.id}" covered set mirrors the envelope');
        }
      }
    });
  });

  group('Review verdict outputs feed the follow-up draft', () {
    // Output key is named like the step's own count keys, so a re-review that
    // overwrites a first-pass review's keys writes its verdict key too.
    const verdictOutputs = {
      'code-review.yaml': {'review-code': 'review-code.verdict', 're-review': 're-review.verdict'},
      'implement-plan.yaml': {'plan-review': 'plan-review.verdict', 're-review': 'plan-review.verdict'},
    };

    for (final entry in verdictOutputs.entries) {
      test('${entry.key} review steps declare the verdict preset beside their counts', () {
        final def = loadBuiltInWorkflow(entry.key);
        for (final stepOutput in entry.value.entries) {
          final step = def.steps.singleWhere((step) => step.id == stepOutput.key);
          expect(step.outputs?[stepOutput.value]?.presetName, 'verdict', reason: '${stepOutput.key} verdict output');
          expect(step.outputs?[stepOutput.value]?.format, OutputFormat.json);
          final countKey = stepOutput.value.replaceAll(RegExp(r'verdict$'), 'gating_findings_count');
          expect(step.outputs?[countKey]?.presetName, 'gating_findings_count', reason: '${stepOutput.key} count');
        }
      });
    }

    test('only those steps declare a verdict', () {
      for (final entry in verdictOutputs.entries) {
        final declared = {
          for (final step in loadBuiltInWorkflow(entry.key).steps)
            if (step.outputs?.values.any((config) => config.presetName == 'verdict') ?? false) step.id,
        };
        expect(declared, entry.value.keys.toSet(), reason: entry.key);
      }
    });
  });

  group('Review output-key naming convention', () {
    // Locks the cross-workflow naming convention documented in
    // docs/guide/workflows.md § Review Output-Key Convention: the key
    // `review_report_path` (bare or `<stepId>.review_report_path`) means a
    // review-report path, and the remediation gate value is named
    // `gating_findings_count` — never a `verdict`-shaped gate. A future edit
    // that reintroduces `review_report_path` as a verdict findings object, or
    // re-points a loop gate, fails here.
    bool isReviewReportPathKey(String key) => key == 'review_report_path' || key.endsWith('.review_report_path');

    test('every review_report_path output key carries the review-report-path preset', () {
      var checked = 0;
      for (final entry in _shippedDefinitions().entries) {
        for (final step in flattenedSteps(entry.value)) {
          for (final output in step.outputs?.entries ?? const <MapEntry<String, OutputConfig>>[]) {
            if (!isReviewReportPathKey(output.key)) continue;
            checked++;
            expect(
              output.value.format,
              OutputFormat.path,
              reason: '${entry.key} → "${step.id}".${output.key} must declare format: path (review-report path)',
            );
            expect(
              output.value.presetName,
              'review_report_path',
              reason:
                  '${entry.key} → "${step.id}".${output.key} must use the review_report_path preset, not a verdict/findings shape',
            );
          }
        }
      }
      expect(checked, greaterThan(0), reason: 'workflows must declare review_report_path outputs');
    });

    test('remediation loop gates name gating_findings_count, never a verdict gate', () {
      var checked = 0;
      for (final entry in _shippedDefinitions().entries) {
        for (final loop in entry.value.loops) {
          if (loop.id != 'remediation-loop') continue;
          checked++;
          for (final gate in [loop.entryGate, loop.exitGate]) {
            if (gate == null) continue;
            expect(
              gate,
              contains('gating_findings_count'),
              reason: '${entry.key} → loop "${loop.id}" gate must read gating_findings_count: "$gate"',
            );
            expect(
              gate,
              isNot(contains('verdict')),
              reason: '${entry.key} → loop "${loop.id}" gate must not branch on a verdict field: "$gate"',
            );
          }
        }
      }
      expect(checked, greaterThan(0), reason: 'built-in + inline workflows must include remediation loops');
    });
  });
}
