// Systematic prompt and structural contract suite for the four built-in
// workflow definitions (implement-story, implement-prd, code-review,
// propose-improvements).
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
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '_support/built_in_workflow_definitions.dart';
import '_support/workflow_test_paths.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Each implementation workflow's code review, which runs beside its
/// `architecture-review`.
const _codeReviewOf = {'implement-story.yaml': 'integrated-review', 'implement-prd.yaml': 'plan-review'};

/// Each inline maintainer copy, the built-in it keeps in step, and the built-in step its copy starts from (null: the
/// first). `review-and-remediate-inline` reviews an implemented branch, so it keeps implement-story's review tail.
const _inlineCopies = {
  'implement-story-inline.yaml': (builtIn: 'implement-story.yaml', from: null),
  'implement-prd-inline.yaml': (builtIn: 'implement-prd.yaml', from: null),
  'review-and-remediate-inline.yaml': (builtIn: 'implement-story.yaml', from: 'integrated-review'),
};

const _checkProbe = 'check-gate-probe';

bool _isProjectCheck(String id) => id == _checkProbe || id.startsWith('fast-check') || id.startsWith('full-check');

/// What the inline copies leave out with the git strategy: `ship` commits and hands publish its pull request, while an
/// inline run leaves the commit to the operator; `MAX_PARALLEL` needs per-story worktrees.
const _builtInOnlySteps = {'ship'};
const _builtInOnlyVariables = {'MAX_PARALLEL'};

Set<String> _promptFlags(WorkflowStep step) =>
    RegExp(r'(?<!\S)--[a-z][a-z-]*').allMatches(allPromptText(step)).map((m) => m[0]!).toSet();

String? _promptMode(WorkflowStep step) => RegExp(r'--mode\s+(\S+)').firstMatch(allPromptText(step))?.group(1);

String _loadSource(String fileName) => File(p.join(workflowDefinitionsDir(), fileName)).readAsStringSync();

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
    test('all four built-in definitions parse cleanly', () {
      for (final file in builtInWorkflows) {
        final def = loadBuiltInWorkflow(file);
        expect(def.name, isNotEmpty, reason: '$file must declare a name');
        expect(def.steps, isNotEmpty, reason: '$file must declare at least one step');
        final report = WorkflowDefinitionValidator().validate(def);
        expect(report.errors, isEmpty, reason: '$file must load without validation errors');
        expect(report.warnings, isEmpty, reason: '$file must load without validation warnings');
      }
    });

    test('every agent step declares a skill', () {
      for (final file in builtInWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          if (step.taskType != WorkflowTaskType.agent) continue;
          expect(step.skill, isNotNull, reason: '$file → step "${step.id}" is type=agent but has no skill:');
          expect(step.skill, isNotEmpty, reason: '$file → step "${step.id}" skill is empty');
        }
      }
    });

    test('every loop declares a bounded maxIterations', () {
      for (final file in builtInWorkflows) {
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
        ('implement-story.yaml', {'full': 7200}),
        ('implement-prd.yaml', {'fast': 1800, 'full': 7200}),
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
      for (final file in const ['implement-story.yaml', 'implement-prd.yaml']) {
        final probe = loadBuiltInWorkflow(file).steps.singleWhere((step) => step.id == _checkProbe);
        expect(probe.onError ?? OnErrorPolicy.fail, OnErrorPolicy.fail, reason: '$file probe failure');
      }
    });

    test('built-in workflows do not include a separate update-state step', () {
      for (final file in builtInWorkflows) {
        final def = loadBuiltInWorkflow(file);
        expect(
          flattenedSteps(def).map((s) => s.id),
          isNot(contains('update-state')),
          reason:
              '$file should let authoring/remediation steps update state docs as needed instead of dispatching a final update-state task',
        );
      }
    });

    test('implement-prd starts with discover-plan-state', () {
      final def = loadBuiltInWorkflow('implement-prd.yaml');
      expect(
        def.steps.first.id,
        'discover-plan-state',
        reason: 'implement-prd must fail fast on missing PRD and expose story_specs for foreach',
      );
      expect(def.steps.first.skill, 'dartclaw-discover-andthen-plan');

      final plan = def.steps.singleWhere((step) => step.id == 'plan');
      expect(
        plan.skill,
        'andthen:plan',
        reason: 'AndThen 1.0 authors the plan and per-story FIS files through one skill',
      );
      expect(plan.entryGate, isNot(contains('story_specs.items isEmpty')));
      expect(plan.entryGate, "plan == null || plan == '' || story_specs == null || story_specs.items == null");

      final inline = loadInlineWorkflow('implement-prd-inline.yaml');
      final inlinePlan = inline.steps.singleWhere((step) => step.id == 'plan');
      expect(inlinePlan.skill, plan.skill);
      expect(inlinePlan.entryGate, isNot(contains('story_specs.items isEmpty')));
      expect(inlinePlan.entryGate, plan.entryGate);
    });

    test('implement-story and code-review do not include project discovery steps', () {
      for (final file in const ['implement-story.yaml', 'code-review.yaml']) {
        final def = loadBuiltInWorkflow(file);
        expect(
          flattenedSteps(def).map((s) => s.id),
          isNot(contains('discover-project')),
          reason: '$file should let downstream skills navigate the project directly',
        );
      }
    });

    test('implement-story and code-review begin with their respective guard/work step', () {
      expect(loadBuiltInWorkflow('implement-story.yaml').steps.first.id, 'detect-spec-input');
      expect(loadBuiltInWorkflow('code-review.yaml').steps.first.id, 'review-code');
    });

    test('spec_path has guard and synthesis producers', () {
      final def = loadBuiltInWorkflow('implement-story.yaml');
      final producers = def.steps.where((step) => step.outputs?.containsKey('spec_path') ?? false);

      expect(producers.map((producer) => producer.id), ['detect-spec-input', 'spec']);
    });

    test('implement-prd review of the plan is opt-in: a gate after plan that revises plan, off by default', () {
      final def = loadBuiltInWorkflow('implement-prd.yaml');
      final ids = def.steps.map((step) => step.id).toList();
      final gate = def.steps.singleWhere((step) => step.id == 'plan-approval');

      expect(ids.indexOf('plan-approval'), ids.indexOf('plan') + 1, reason: 'the gate sits right after the plan step');
      expect(ids.indexOf('story-pipeline'), ids.indexOf('plan-approval') + 1, reason: 'no story runs before it');
      expect(gate.taskType, WorkflowTaskType.approval);
      expect(gate.revise, 'plan');
      expect(gate.entryGate, 'PLAN_REVIEW == true');
      expect(gate.prompt, contains('{{context.plan}}'));
      expect(def.variables['PLAN_REVIEW']?.defaultValue, 'false');
      expect(def.variables['PLAN_REVIEW']?.required, isFalse);
    });

    test('implement-prd runs implement → review → nested loop per story', () {
      final def = loadBuiltInWorkflow('implement-prd.yaml');
      expect(flattenedSteps(def).where((step) => step.id == 'refactor'), isEmpty);
      expect(flattenedSteps(def).where((step) => step.id == 'simplify-code'), isEmpty);

      final storyPipeline = def.nodes.whereType<ForeachNode>().singleWhere((node) => node.stepId == 'story-pipeline');
      final stepIds = storyPipeline.childStepIds;
      expect(stepIds.indexOf('review-story'), stepIds.indexOf('implement') + 1);
      expect(stepIds.indexOf('story-remediation'), stepIds.indexOf('review-story') + 1);

      // The per-story loop is a foreach-owned loop with the converging shape.
      final loop = def.loops.singleWhere((l) => l.id == 'story-remediation');
      expect(loop.steps, ['remediate-story', 're-review-story']);
      expect(loop.onMaxIterations, WorkflowLoop.onMaxIterationsEscalate);
      expect(loop.exitGate, 'gating_findings_count == 0');
      final review = flattenedSteps(def).singleWhere((step) => step.id == 'review-story');
      expect(allPromptText(review), contains('--mode gap,code,security'));
      // The loop controller declares no outputs (no review-key leak to plan level).
      final loopController = flattenedSteps(def).singleWhere((step) => step.id == 'story-remediation');
      expect(loopController.outputKeys, isEmpty);
    });

    test('implement-story reviews directly after implement', () {
      final def = loadBuiltInWorkflow('implement-story.yaml');
      expect(flattenedSteps(def).where((step) => step.id == 'refactor'), isEmpty);
      expect(flattenedSteps(def).where((step) => step.id == 'simplify-code'), isEmpty);

      final stepIds = def.steps.map((step) => step.id).toList();
      expect(stepIds.indexOf('integrated-review'), stepIds.indexOf('implement') + 1);

      final implement = def.steps.singleWhere((step) => step.id == 'implement');
      expect(implement.maxRetries, 1);
    });

    test('both implementation workflows end on an unattended ship whose pull request publish opens', () {
      for (final file in ['implement-prd.yaml', 'implement-story.yaml']) {
        final def = loadBuiltInWorkflow(file);
        final ship = def.steps.last;
        expect(ship.id, 'ship', reason: file);
        expect(ship.skill, 'andthen:ship', reason: file);
        // --auto: no push question; --no-push: publish, not ship, pushes the reviewed candidate and opens the PR from
        // the pull-request.json handoff ship writes into the step's artifacts dir.
        expect(
          allPromptText(ship),
          startsWith('--auto --no-push --output-dir "\$DARTCLAW_STEP_ARTIFACTS_DIR"'),
          reason: file,
        );
        expect(def.gitStrategy?.publish, isTrue, reason: file);
        expect(def.gitStrategy?.publishPullRequest, 'pull_request', reason: file);
        final output = ship.outputs!['pull_request']!;
        expect(output.format, OutputFormat.path, reason: file);
        expect((output.resolverOverride as FileSystemOutput?)?.pathPattern, 'pull-request.json', reason: file);
        expect(
          ship.inputs,
          containsAll(['architecture-review.review_report_path', '${_codeReviewOf[file]}.review_report_path']),
          reason: '$file: ship reads both reviews\' latest reports',
        );
      }
    });

    test('both implementation workflows run two scoped reviews, each with its own fix step', () {
      for (final MapEntry(key: file, value: codeReview) in _codeReviewOf.entries) {
        final def = loadBuiltInWorkflow(file);
        final steps = {for (final s in flattenedSteps(def)) s.id: s};
        expect(steps.values.where((s) => s.taskType == WorkflowTaskType.aggregateReviews), isEmpty, reason: file);
        expect(
          def.nodes.whereType<ParallelGroupNode>().map((node) => node.stepIds),
          contains(equals([codeReview, 'architecture-review'])),
          reason: '$file: the first-pass reviews run side by side',
        );
        final loop = def.loops.singleWhere((l) => l.id == 'remediation-loop');
        expect(
          loop.entryGate,
          '$codeReview.gating_findings_count > 0 || architecture-review.gating_findings_count > 0',
          reason: file,
        );
        expect(
          loop.exitGate,
          '$codeReview.gating_findings_count == 0 && architecture-review.gating_findings_count == 0',
          reason: file,
        );
        for (final (review, fix, reReview) in [
          (codeReview, 'remediate', 're-review'),
          ('architecture-review', 'remediate-architecture', 're-architecture-review'),
        ]) {
          final keys = ['$review.review_report_path', '$review.findings_count', '$review.gating_findings_count'];
          expect(steps[review]!.outputKeys, containsAll(keys), reason: '$file → $review');
          expect(steps[reReview]!.outputKeys, containsAll(keys), reason: '$file → $reReview overwrites $review');
          expect(steps[fix]!.entryGate, '$review.gating_findings_count > 0', reason: '$file → $fix gate');
          expect(allPromptText(steps[fix]!).trim(), '--auto {{context.$review.review_report_path}}', reason: fix);
          expect(loop.steps, containsAll([fix, reReview]), reason: file);
        }
        expect(steps['architecture-review']!.skill, 'andthen:architecture', reason: file);
        expect(allPromptText(steps['architecture-review']!), startsWith('--mode review --auto'), reason: file);
      }
    });

    test('inline implement-prd mirrors the per-story nested-loop shape', () {
      final def = loadInlineWorkflow('implement-prd-inline.yaml');
      expect(flattenedSteps(def).where((step) => step.id == 'refactor'), isEmpty);
      expect(flattenedSteps(def).where((step) => step.id == 'simplify-code'), isEmpty);

      final storyPipeline = def.nodes.whereType<ForeachNode>().singleWhere((node) => node.stepId == 'story-pipeline');
      final stepIds = storyPipeline.childStepIds;
      expect(stepIds.indexOf('review-story'), stepIds.indexOf('implement') + 1);
      expect(stepIds.indexOf('story-remediation'), stepIds.indexOf('review-story') + 1);

      final loop = def.loops.singleWhere((l) => l.id == 'story-remediation');
      expect(loop.steps, ['remediate-story', 're-review-story']);
      expect(loop.exitGate, 'gating_findings_count == 0');
      final loopController = flattenedSteps(def).singleWhere((step) => step.id == 'story-remediation');
      expect(loopController.outputKeys, isEmpty);
    });
  });

  group('Inline maintainer copies keep their built-in pipelines', () {
    // Prompt prose may differ (inline reviews scope by the FIS, having no base ref) and mutating inline steps omit
    // tool grants; the pipeline itself – steps, skills, flags, gates, output keys – may not.
    for (final MapEntry(key: file, value: (:builtIn, :from)) in _inlineCopies.entries) {
      test('$file keeps $builtIn\'s steps${from == null ? '' : ' from $from on'}', () {
        final inline = loadInlineWorkflow(file);
        final source = loadBuiltInWorkflow(builtIn);
        final sourceSteps = flattenedSteps(source).toList();
        final kept = sourceSteps
            .skip(from == null ? 0 : sourceSteps.indexWhere((s) => s.id == from))
            .where((s) => !_builtInOnlySteps.contains(s.id))
            .toList();
        final copied = flattenedSteps(inline).toList();

        expect(copied.map((s) => s.id), kept.map((s) => s.id), reason: '$file step ids and order');
        for (final (i, copy) in copied.indexed) {
          // A review-only workflow never takes over exec-plan's full tier.
          final original = from != null && copy.id == 'full-check'
              ? flattenedSteps(loadBuiltInWorkflow('code-review.yaml')).singleWhere((step) => step.id == copy.id)
              : kept[i];
          final at = '$file → ${copy.id}';
          if (_isProjectCheck(copy.id)) {
            expect(copy.toJson(), original.toJson(), reason: '$at check definition');
            continue;
          }
          expect(copy.skill, original.skill, reason: '$at skill');
          expect(copy.taskType, original.taskType, reason: '$at type');
          expect(copy.parallel, original.parallel, reason: '$at parallel');
          expect(copy.entryGate, original.entryGate, reason: '$at entryGate');
          expect(copy.onFailure, original.onFailure, reason: '$at onFailure');
          expect(copy.maxRetries, original.maxRetries, reason: '$at maxRetries');
          expect(copy.outputKeys.toSet(), original.outputKeys.toSet(), reason: '$at output keys');
          expect(_promptMode(copy), _promptMode(original), reason: '$at --mode');
          expect(_promptFlags(copy), _promptFlags(original), reason: '$at flags');
          if (copy.skill == 'andthen:exec-plan') {
            expect(allPromptText(copy), allPromptText(original), reason: '$at exec-plan invocation');
          }
        }
        final sourceLoops = {for (final loop in source.loops) loop.id: loop};
        for (final loop in inline.loops) {
          final original = sourceLoops[loop.id]!;
          final at = '$file → ${loop.id}';
          expect(loop.entryGate, original.entryGate, reason: '$at entryGate');
          expect(loop.exitGate, original.exitGate, reason: '$at exitGate');
          expect(loop.steps, original.steps, reason: '$at body');
          final remediation = loop.id == 'remediation-loop';
          expect(loop.maxIterations, remediation ? 5 : original.maxIterations, reason: '$at iteration limit');
          expect(loop.onMaxIterations, remediation ? 'continue' : original.onMaxIterations, reason: '$at exhaustion');
        }
        if (from == null) {
          expect(
            inline.variables.keys.toSet(),
            containsAll(source.variables.keys.toSet().difference(_builtInOnlyVariables)),
            reason: '$file variables',
          );
        }
      });
    }

    test('multi-agent-review-inline shares code-review’s check steps and loop', () {
      final inline = loadInlineWorkflow('multi-agent-review-inline.yaml');
      final source = loadBuiltInWorkflow('code-review.yaml');
      final remediation = inline.nodes.whereType<LoopNode>().singleWhere((node) => node.loopId == 'remediation-loop');
      final fullCheck = inline.nodes.whereType<ActionNode>().singleWhere((node) => node.stepId == 'full-check');
      expect(inline.nodes.indexOf(remediation), lessThan(inline.nodes.indexOf(fullCheck)));
      expect(
        flattenedSteps(inline).where((step) => _isProjectCheck(step.id)).map((step) => step.toJson()),
        flattenedSteps(source).where((step) => _isProjectCheck(step.id)).map((step) => step.toJson()),
      );
      expect(
        inline.loops.singleWhere((loop) => loop.id == 'full-check-fix-loop').toJson(),
        source.loops.singleWhere((loop) => loop.id == 'full-check-fix-loop').toJson(),
      );
      expect(inline.loops.singleWhere((loop) => loop.id == 'remediation-loop').onMaxIterations, 'continue');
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
      expect(step.skill, 'dartclaw-propose-improvements');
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
      for (final file in builtInWorkflows) {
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
      for (final file in builtInWorkflows) {
        final def = loadBuiltInWorkflow(file);
        for (final step in flattenedSteps(def)) {
          if (step.id != 'implement' && step.id != 'remediate' && step.id != 'remediate-story') continue;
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
      for (final file in builtInWorkflows) {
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
      for (final file in const ['implement-story.yaml', 'implement-prd.yaml']) {
        final steps = flattenedSteps(loadBuiltInWorkflow(file)).where((step) => step.skill == 'andthen:exec-plan');
        expect(steps, isNotEmpty);
        for (final step in steps) {
          expect(step.allowedTools, contains('claude:Agent'), reason: '$file ${step.id} delegates required reviews');
        }
      }
    });

    test('review steps permit independent Claude passes without granting file edits', () {
      final definitions = <String, WorkflowDefinition>{
        for (final file in reviewingWorkflows) file: loadBuiltInWorkflow(file),
        for (final file in const [
          'implement-story-inline.yaml',
          'implement-prd-inline.yaml',
          'review-and-remediate-inline.yaml',
          'multi-agent-review-inline.yaml',
        ])
          file: loadInlineWorkflow(file),
      };
      for (final entry in definitions.entries) {
        final reviews = flattenedSteps(entry.value).where((step) => step.skill == 'andthen:review');
        expect(reviews, isNotEmpty, reason: entry.key);
        for (final step in reviews) {
          expect(
            step.allowedTools,
            contains('claude:Agent'),
            reason: '${entry.key} ${step.id} delegates review passes',
          );
          expect(
            step.allowedTools,
            isNot(contains('file_edit')),
            reason: '${entry.key} ${step.id} writes reports only',
          );
        }
      }
    });

    test('re-review steps hold review-only grants (no file_edit)', () {
      // A re-review re-runs the original review (no --fix), so it must not carry
      // the file_edit mutation grant.
      var checked = 0;
      for (final file in builtInWorkflows) {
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
      final customImplement = loadInlineWorkflow('implement-story-inline.yaml').steps
          .singleWhere((s) => s.id == 'implement');
      expect(customImplement.maxRetries, 1, reason: 'custom implement must retry transient harness failures');
    });

    test('discovery/classification steps are read-only', () {
      final plan = loadBuiltInWorkflow('implement-prd.yaml');
      final discover = plan.steps.firstWhere((s) => s.id == 'discover-plan-state');
      expect(discover.allowedTools, isNotNull);
      expect(
        discover.allowedTools,
        isNot(contains('file_write')),
        reason: 'implement-prd → discover-plan-state must never include file_write',
      );

      final spec = loadBuiltInWorkflow('implement-story.yaml');
      final detect = spec.steps.firstWhere((s) => s.id == 'detect-spec-input');
      expect(detect.allowedTools, isNotNull);
      expect(
        detect.allowedTools,
        isNot(contains('file_write')),
        reason: 'implement-story → detect-spec-input must never include file_write',
      );
    });

    test('remediation steps use the installed fix skill with a report path', () {
      // Step id → the context key holding the report it fixes.
      const expectedSteps = <String, Map<String, String>>{
        'implement-story.yaml': {
          'remediate': 'integrated-review.review_report_path',
          'remediate-architecture': 'architecture-review.review_report_path',
        },
        'implement-prd.yaml': {
          'remediate-story': 'review_report_path',
          'remediate': 'plan-review.review_report_path',
          'remediate-architecture': 'architecture-review.review_report_path',
        },
        'code-review.yaml': {'remediate': 'review_report_path'},
        'implement-story-inline.yaml': {
          'remediate': 'integrated-review.review_report_path',
          'remediate-architecture': 'architecture-review.review_report_path',
        },
        'implement-prd-inline.yaml': {
          'remediate-story': 'review_report_path',
          'remediate': 'plan-review.review_report_path',
          'remediate-architecture': 'architecture-review.review_report_path',
        },
        'multi-agent-review-inline.yaml': {'remediate': 'review_report_path'},
        'review-and-remediate-inline.yaml': {
          'remediate': 'integrated-review.review_report_path',
          'remediate-architecture': 'architecture-review.review_report_path',
        },
      };

      for (final entry in expectedSteps.entries) {
        final def = builtInWorkflows.contains(entry.key)
            ? loadBuiltInWorkflow(entry.key)
            : loadInlineWorkflow(entry.key);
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
      final files = <({String file, WorkflowDefinition definition})>[
        for (final file in builtInWorkflows) (file: file, definition: loadBuiltInWorkflow(file)),
        for (final file in const [
          'implement-story-inline.yaml',
          'implement-prd-inline.yaml',
          'multi-agent-review-inline.yaml',
          'review-and-remediate-inline.yaml',
        ])
          (file: file, definition: loadInlineWorkflow(file)),
      ];
      var checked = 0;

      for (final entry in files) {
        for (final step in flattenedSteps(entry.definition)) {
          if (step.skill != 'andthen:implement-fix') continue;
          checked++;
          expect(step.onFailure, OnFailurePolicy.fail, reason: '${entry.file} → "${step.id}" retry policy');
          expect(step.maxRetries, isNull, reason: '${entry.file} → "${step.id}" retry budget');
        }
      }

      expect(checked, greaterThan(0), reason: 'workflows must include remediation steps');
    });

    test('andthen:review report outputs direct writes into the host-owned step artifacts dir', () {
      var checked = 0;
      for (final file in builtInWorkflows) {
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

    test('aggregated review sources prefix every output key with the step id', () {
      // Convention: a review step that feeds an aggregate-reviews step prefixes
      // ALL its output keys with its step id (`<stepId>.review_report_path`,
      // `<stepId>.findings_count`, `<stepId>.gating_findings_count`). The host
      // accepts the skill's bare-suffix emission via the filesystem-claim alias,
      // so prefixing is always collision-safe. Locks out the historical
      // three-strategy split (bare `review_report_path`, distinct
      // `architecture_review_findings`, prefixed council key).
      final definitions = <String, WorkflowDefinition>{
        for (final file in builtInWorkflows) file: loadBuiltInWorkflow(file),
        for (final file in const [
          'implement-story-inline.yaml',
          'implement-prd-inline.yaml',
          'review-and-remediate-inline.yaml',
          'multi-agent-review-inline.yaml',
        ])
          file: loadInlineWorkflow(file),
      };
      var checked = 0;

      for (final entry in definitions.entries) {
        final aggregate = flattenedSteps(entry.value)
            .where((s) => s.taskType == WorkflowTaskType.aggregateReviews)
            .firstOrNull;
        if (aggregate == null) continue;
        final stepsById = {for (final s in flattenedSteps(entry.value)) s.id: s};

        for (final sourceId in aggregate.aggregateReviews ?? const <String>[]) {
          final source = stepsById[sourceId]!;
          checked++;
          final prefix = '$sourceId.';
          for (final key in source.outputs?.keys ?? const <String>[]) {
            expect(
              key,
              startsWith(prefix),
              reason: '${entry.key} → source "$sourceId" output key "$key" must be prefixed with its step id',
            );
          }
          final reportOutput = _reviewReportPathOutput(source);
          expect(reportOutput?.key, '$sourceId.review_report_path', reason: '${entry.key} → "$sourceId" report key');
          expect(
            source.outputs?.containsKey('review_report_path'),
            isNot(isTrue),
            reason: '${entry.key} → "$sourceId" must not declare a bare review_report_path',
          );
          expect(
            source.outputs?.containsKey('architecture_review_findings'),
            isNot(isTrue),
            reason: '${entry.key} → "$sourceId" must not declare the legacy architecture_review_findings',
          );
        }
      }
      expect(checked, greaterThan(0), reason: 'workflows must include aggregated review source steps');
    });

    test('multi-agent review aggregates both first passes and re-review overwrites simple names', () {
      const file = 'multi-agent-review-inline.yaml';
      final def = loadInlineWorkflow(file);
      final steps = {for (final s in flattenedSteps(def)) s.id: s};
      final aggregate = steps['review-aggregate']!;
      final loop = def.loops.firstWhere((l) => l.id == 'remediation-loop');
      final remediate = steps['remediate']!;
      final reReview = steps['re-review']!;

      expect(aggregate.taskType, WorkflowTaskType.aggregateReviews);
      expect(aggregate.aggregateReviews, ['codex-review', 'claude-review']);
      expect(aggregate.outputKeys.toSet(), {'review_report_path', 'findings_count', 'gating_findings_count'});
      expect(loop.entryGate, 'gating_findings_count > 0');
      expect(loop.exitGate, 'gating_findings_count == 0');
      expect(remediate.entryGate, 'gating_findings_count > 0');
      // review_report_path is interpolated inline in the prompt, so declaring it
      // as an input would be a redundant no-op (no-op-inputs rule).
      expect(remediate.inputs, isNot(contains('review_report_path')));
      expect(allPromptText(remediate).trim(), '--auto {{context.review_report_path}}');
      expect(reReview.outputKeys, containsAll(['review_report_path', 'findings_count', 'gating_findings_count']));
      expect(reReview.outputKeys, isNot(contains('re-review.gating_findings_count')));
    });

    test('remediation loop gates use gating findings, not total findings', () {
      final definitions = <String, WorkflowDefinition>{
        for (final file in reviewingWorkflows) file: loadBuiltInWorkflow(file),
        for (final file in const [
          'implement-story-inline.yaml',
          'implement-prd-inline.yaml',
          'review-and-remediate-inline.yaml',
        ])
          file: loadInlineWorkflow(file),
      };

      for (final entry in definitions.entries) {
        final loop = entry.value.loops.singleWhere((candidate) => candidate.id == 'remediation-loop');
        expect(loop.entryGate, contains('gating_findings_count'), reason: '${entry.key} loop entry gate');
        expect(loop.entryGate, isNot(matches(RegExp(r'(^|[^A-Za-z0-9_.-])findings_count\s*>'))));
        expect(loop.exitGate, contains('gating_findings_count'), reason: '${entry.key} loop exit gate');
        final remediate = flattenedSteps(entry.value).singleWhere((step) => step.id == 'remediate');
        expect(
          remediate.entryGate,
          anyOf(isNull, contains('gating_findings_count')),
          reason: '${entry.key} remediate gate',
        );
      }
    });

    test('built-in review steps declare a gating findings count', () {
      // Counts are no longer derivable from a verdict, so a review step that
      // stops declaring `gating_findings_count` leaves its remediation loop
      // gating on nothing.
      final reviewCountKeys = <String>{};
      for (final file in builtInWorkflows) {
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

      for (final file in builtInWorkflows) {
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

    test('implement-prd: only discover-plan-state opts in to FEATURE', () {
      final def = loadBuiltInWorkflow('implement-prd.yaml');
      for (final step in flattenedSteps(def)) {
        final opts = step.workflowVariables;
        if (step.id == 'discover-plan-state') {
          expect(opts, contains('FEATURE'));
          continue;
        }
        expect(opts, isNot(contains('FEATURE')), reason: 'step "${step.id}" must not opt in to FEATURE');
      }
    });

    test('implement-prd: no non-discovery step references {{FEATURE}} in prompt text', () {
      final def = loadBuiltInWorkflow('implement-prd.yaml');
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

    test('implement-story: only detect-spec-input opts in to FEATURE', () {
      // The `spec` step interpolates {{FEATURE}} inline by design, so its
      // workflowVariables opt-in would be a redundant no-op – only the read-only
      // detect-spec-input classifier auto-frames FEATURE as untrusted data.
      final def = loadBuiltInWorkflow('implement-story.yaml');
      for (final step in flattenedSteps(def)) {
        final opts = step.workflowVariables;
        if (step.id == 'detect-spec-input') {
          expect(opts, contains('FEATURE'));
          continue;
        }
        expect(opts, isNot(contains('FEATURE')), reason: 'step "${step.id}" must not opt in to FEATURE');
      }
    });

    test('implement-story: no non-detection/spec step references {{FEATURE}} in prompt text', () {
      final def = loadBuiltInWorkflow('implement-story.yaml');
      final engine = WorkflowTemplateEngine();
      for (final step in flattenedSteps(def)) {
        if (step.id == 'detect-spec-input' || step.id == 'spec') continue;
        final text = allPromptText(step);
        if (text.isEmpty) continue;
        final refs = engine.extractVariableReferences(text);
        expect(refs, isNot(contains('FEATURE')));
        expect(text, isNot(contains('<FEATURE>')));
      }
    });

    test('code-review: no step opts in to TARGET/BRANCH/PR_NUMBER/BASE_BRANCH (all inline by design)', () {
      // review-code and re-review both interpolate these variables inline as the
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

    test('built-in and inline workflows exercise generic shorthand presets', () {
      final defs = [
        for (final file in builtInWorkflows) loadBuiltInWorkflow(file),
        for (final file in inlineWorkflows) loadInlineWorkflow(file),
      ];
      final usedPresetNames = <String>{};
      for (final def in defs) {
        for (final step in flattenedSteps(def)) {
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
      final parser = WorkflowDefinitionParser();
      final specInferred = parser.parse(_loadSource('implement-story.yaml'));
      for (final stepId in ['detect-spec-input', 'spec']) {
        final inferred = flattenedSteps(specInferred).singleWhere((step) => step.id == stepId);
        expect(inferred.outputs!['spec_path']!.resolverOverride, isA<FileSystemOutput>(), reason: '$stepId.spec_path');
      }

      // `format: path` + `pathPattern` is now the only way to declare a
      // filesystem resolver, so each path output carries its own selector.
      final planInferred = parser.parse(_loadSource('implement-prd.yaml'));
      final discover = flattenedSteps(planInferred).singleWhere((step) => step.id == 'discover-plan-state');
      for (final key in const ['prd', 'plan', 'technical_research']) {
        expect(discover.outputs![key]!.resolverOverride, isA<FileSystemOutput>(), reason: key);
      }
    });

    test('built-in YAML does not restate inferable output plumbing', () {
      for (final file in const ['implement-story.yaml', 'implement-prd.yaml']) {
        final source = _loadSource(file);
        expect(
          RegExp(r'^\s*format:\s*json\s*\n\s*schema:\s*non_negative_integer\s*$', multiLine: true).allMatches(source),
          isEmpty,
          reason: '$file should rely on non_negative_integer preset format inference',
        );
      }
    });

    test('every findings_count output uses a structured non-negative integer schema', () {
      final definitions = <String, WorkflowDefinition>{
        for (final file in builtInWorkflows) file: loadBuiltInWorkflow(file),
        for (final file in inlineWorkflows) file: loadInlineWorkflow(file),
      };

      for (final definitionEntry in definitions.entries) {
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
      final planDefs = <String, WorkflowDefinition>{
        'implement-prd.yaml': loadBuiltInWorkflow('implement-prd.yaml'),
        'implement-prd-inline.yaml': loadInlineWorkflow('implement-prd-inline.yaml'),
      };
      for (final entry in planDefs.entries) {
        final discover = flattenedSteps(entry.value).firstWhere((s) => s.id == 'discover-plan-state');
        final storySpecs = discover.outputs!['story_specs']!;
        expect(storySpecs.presetName, 'story_specs', reason: '${entry.key} → discover-plan-state story_specs preset');
        expect(storySpecs.format, OutputFormat.json, reason: '${entry.key} → story_specs format');
        expect(
          storySpecs.outputMode,
          OutputMode.structured,
          reason: '${entry.key} → story_specs must be schema-validated (outputMode: structured)',
        );
        expect(storySpecs.hasSchema, isTrue, reason: '${entry.key} → story_specs carries a schema');
        for (final key in ['prd', 'plan']) {
          expect(
            discover.outputs![key]!.format,
            OutputFormat.path,
            reason: '${entry.key} → discover-plan-state $key is format: path',
          );
        }
      }

      final specDefs = <String, WorkflowDefinition>{
        'implement-story.yaml': loadBuiltInWorkflow('implement-story.yaml'),
        'implement-story-inline.yaml': loadInlineWorkflow('implement-story-inline.yaml'),
      };
      for (final entry in specDefs.entries) {
        final detect = flattenedSteps(entry.value).firstWhere((s) => s.id == 'detect-spec-input');
        expect(
          detect.outputs!['spec_path']!.format,
          OutputFormat.path,
          reason: '${entry.key} → detect-spec-input.spec_path is format: path',
        );
        expect(
          outputResolverFor('spec_source', detect.outputs!['spec_source']),
          isA<InlineOutput>(),
          reason: '${entry.key} → detect-spec-input.spec_source narrative resolver',
        );
      }
    });

    test('detect-spec-input claims every declared output through the envelope, spec_source included', () {
      // Deleting the inline channel deleted the only channel `*_source` had.
      // Leaving it out of the envelope would leave `entryGate: "spec_source ==
      // synthesized"` permanently false and silently reuse a reusable spec.
      final specDefs = <String, WorkflowDefinition>{
        'implement-story.yaml': loadBuiltInWorkflow('implement-story.yaml'),
        'implement-story-inline.yaml': loadInlineWorkflow('implement-story-inline.yaml'),
      };
      for (final entry in specDefs.entries) {
        final detect = flattenedSteps(entry.value).firstWhere((s) => s.id == 'detect-spec-input');
        expect(stepNeedsFinalizer(detect, detect.outputs), isTrue, reason: '${entry.key} → finalizer step');
        final covered = modelDerivedFinalizerKeys(detect, detect.outputs);
        expect(covered, containsAll(const ['spec_path', 'spec_source']), reason: '${entry.key} → covered set');

        final schema = buildExecutionEnvelopeSchema(detect, detect.outputs)!;
        final required = ((schema['properties'] as Map)['outputs'] as Map)['required'];
        expect(required, containsAll(covered), reason: '${entry.key} → envelope requires every covered key');

        final prompt = const PromptAugmenter().augment(
          'classify',
          outputs: detect.outputs,
          outputKeys: detect.outputKeys,
          finalizerCoveredKeys: covered,
        );
        // The *emission* rides the envelope; the meaning does not. The main
        // turn is told what each key decides — without `spec_source`'s
        // description the classifier answered from its input alone and the
        // `spec_source == synthesized` gate went the wrong way on a live run.
        expect(prompt, contains('"spec_source"'), reason: '${entry.key} → the step states what it must determine');
        expect(
          prompt,
          contains("'existing' for a reusable FIS"),
          reason: '${entry.key} → the YAML description is the contract text',
        );
        expect(
          prompt,
          isNot(contains('<workflow-context>')),
          reason: '${entry.key} → the emission protocol stays with the finalizer',
        );
      }
    });

    test('only synthesis requires a nonempty spec path in both one-story workflows', () {
      final definitions = {
        'implement-story.yaml': loadBuiltInWorkflow('implement-story.yaml'),
        'implement-story-inline.yaml': loadInlineWorkflow('implement-story-inline.yaml'),
      };
      for (final entry in definitions.entries) {
        final detect = entry.value.steps.singleWhere((step) => step.id == 'detect-spec-input');
        final spec = entry.value.steps.singleWhere((step) => step.id == 'spec');
        expect(detect.outputs!['spec_path']!.inlineSchema, {'type': 'string'}, reason: entry.key);
        expect(spec.outputs!['spec_path']!.inlineSchema, {'type': 'string', 'minLength': 1}, reason: entry.key);
        final envelope = buildExecutionEnvelopeSchema(spec, spec.outputs)!;
        final outputs = (envelope['properties'] as Map)['outputs'] as Map;
        final path = (outputs['properties'] as Map)['spec_path'] as Map;
        expect(path['type'], ['string', 'null'], reason: entry.key);
        expect(path['minLength'], 1, reason: entry.key);
      }
    });

    // A provider that enforces no schema receives the finalizer prompt and
    // nothing else, so every field host validation requires has to be named in
    // it — including the required fields of an array element, which is what
    // rejected a live run's envelope on `parallel` / `wave` / `phase`.
    test('the finalizer prompt carries the complete root schema and required story fields', () {
      final def = loadBuiltInWorkflow('implement-prd.yaml');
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

    test('every git-tracked definition\'s model-derived keys equal its envelope required set', () {
      for (final file in [...builtInWorkflows, ...inlineWorkflows]) {
        final def = builtInWorkflows.contains(file) ? loadBuiltInWorkflow(file) : loadInlineWorkflow(file);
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
      'implement-prd.yaml': {
        'review-story': 'verdict',
        'plan-review': 'plan-review.verdict',
        're-review': 'plan-review.verdict',
      },
      'implement-story.yaml': {
        'integrated-review': 'integrated-review.verdict',
        're-review': 'integrated-review.verdict',
      },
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
    Map<String, WorkflowDefinition> conventionDefinitions() => {
      for (final file in builtInWorkflows) file: loadBuiltInWorkflow(file),
      for (final file in const [
        'implement-story-inline.yaml',
        'implement-prd-inline.yaml',
        'review-and-remediate-inline.yaml',
      ])
        file: loadInlineWorkflow(file),
    };

    bool isReviewReportPathKey(String key) => key == 'review_report_path' || key.endsWith('.review_report_path');

    test('every review_report_path output key carries the review-report-path preset', () {
      var checked = 0;
      for (final entry in conventionDefinitions().entries) {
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
      for (final entry in conventionDefinitions().entries) {
        for (final loop in entry.value.loops) {
          if (loop.id != 'remediation-loop' && loop.id != 'story-remediation') continue;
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
