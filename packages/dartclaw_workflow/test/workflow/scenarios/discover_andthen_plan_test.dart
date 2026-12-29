@Tags(['component'])
library;

import 'dart:convert';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show WorkflowStep;
import 'package:dartclaw_workflow/src/workflow/execution_envelope_schema.dart' show buildExecutionEnvelopeSchema;
import 'package:dartclaw_workflow/src/workflow/schema_validator.dart' show SchemaValidator;
import 'package:dartclaw_workflow/src/workflow/story_specs_contract_validator.dart' show validateStorySpecsContract;
import 'package:test/test.dart';

import '../_support/built_in_workflow_definitions.dart';
import '../scenario_test_support.dart';

// scenario-types: discovery, plan-json

final WorkflowStep _discoverStep = loadBuiltInWorkflow('implement-plan.yaml').steps
    .singleWhere((step) => step.id == 'discover-plan-state');

void main() {
  group('dartclaw:discover-andthen-plan handoff', () {
    test('skill contract states the accepted input, every refusal and the outputs of each start', () async {
      final harness = await ScenarioTaskHarness.create();
      addTearDown(harness.dispose);

      final skill = harness.readRepoFile('plugin/skills/discover-andthen-plan/SKILL.md');
      // The file wraps prose at a fixed width, so clauses are matched on one line.
      String section(String heading) {
        final start = skill.indexOf('\n## $heading\n');
        expect(start, isNot(-1), reason: '§ $heading');
        final end = skill.indexOf('\n## ', start + 4);
        return skill.substring(start, end == -1 ? skill.length : end).replaceAll(RegExp(r'\s+'), ' ');
      }

      final classification = section('Classification');
      for (final refused in const [
        'free text',
        'a path that does not exist or lies outside the project',
        'a PRD',
        'a `plan.json` file (its directory is the input)',
        'any other document that is not a story\'s spec',
        'a directory with no `plan.json`',
      ]) {
        expect(classification, contains(refused), reason: 'refused input');
      }
      expect(classification, contains('both `**Plan**:` and `**Story-ID**:` appear between its H1 and first `##`'));
      expect(classification, contains('`**S01 …**` / **Given** / **When** / **Then**'));
      expect(classification, contains('`**TI01**` tasks'));
      expect(classification, contains('regardless of FIS-like headings'));
      expect(classification, contains('A filename alone never qualifies a file'));

      expect(
        section('Plan Fields'),
        contains('For either start, refuse if `prd` names a file that does not exist inside the project'),
      );

      final planStart = section('Plan Start');
      expect(planStart, contains('depends on a `skipped` story, directly or through other stories to run, refuse'));
      expect(planStart, contains('naming each such story and the skipped one it depends on'));
      expect(planStart, contains('has `fis: null` or names a file that does not exist'));
      expect(planStart, contains('refuse, naming each such story and saying that `andthen:plan` writes its spec'));

      final storyStart = section('Story Start');
      expect(
        storyStart,
        contains(
          'Refuse if that path is absolute or leads outside the project, if that file does not exist, or if no row in '
          'it has a `fis` that is this spec',
        ),
      );
      expect(storyStart, contains('status is `skipped`, refuse, naming the story'));
      expect(storyStart, contains('refuse if any `dependsOn` story is not literally `done`'));
      expect(storyStart, contains('naming the story and each such dependency'));
      expect(storyStart, contains('status is `done`, the story start is valid and has no story to run'));
      expect(storyStart, contains('Emit exactly this one story, with `dependencies: []`'));

      final refusal = section('Refusal');
      expect(refusal, contains('outcome `failed`'));
      expect(
        refusal,
        contains('`implement-plan accepts the directory of an AndThen plan or the spec file of one story in it.`'),
      );
      expect(refusal, contains('`plan` and `review_target` are `null`, `prd` is empty'));

      final contract = section('Output Contract');
      expect(contract, contains('| `run_scope` | `plan` | `story` |'));
      expect(contract, contains("| `review_target` | the `plan.json` | the story's spec |"));
      expect(contract, contains('empty when it is `null`'));
      // Examples for DartClaw's skills live in SKILL.md alongside the contract –
      // the workflow YAML does not duplicate them via outputExamples. They show
      // the envelope's `outputs`, never a tagged block.
      expect(skill, contains('execution envelope'));
      expect(skill, isNot(contains('<workflow-context>')));
    });

    test('every Output Contract example satisfies the declared discovery outputs', () async {
      final harness = await ScenarioTaskHarness.create();
      addTearDown(harness.dispose);
      final skill = harness.readRepoFile('plugin/skills/discover-andthen-plan/SKILL.md');
      final examples = [
        for (final match in RegExp(r'```json\n([\s\S]*?)\n```').allMatches(skill))
          jsonDecode(match.group(1)!) as Map<String, dynamic>,
      ];
      final outputsSchema =
          ((buildExecutionEnvelopeSchema(_discoverStep, _discoverStep.outputs)!['properties']
                      as Map<String, dynamic>)['outputs']
                  as Map)
              .cast<String, dynamic>();

      expect(examples.map((example) => (example['run_scope'], (example['story_specs'] as Map)['items'].length)), [
        ('plan', 2),
        ('story', 1),
        ('plan', 0),
      ]);
      for (final example in examples) {
        // Optional story fields are nullable in the schema; the finalizer adds them.
        for (final item in ((example['story_specs'] as Map)['items'] as List).cast<Map<String, dynamic>>()) {
          for (final key in const ['parallel', 'wave', 'phase', 'risk', 'spec_source', 'spec_confidence']) {
            item.putIfAbsent(key, () => null);
          }
        }
        expect(const SchemaValidator().validate(example, outputsSchema), isEmpty);
        expect(validateStorySpecsContract(example['story_specs']).validationFailure, isNull);
      }
    });

    test('extracts the outputs of a plan start', () async {
      final harness = await ScenarioTaskHarness.create();
      addTearDown(harness.dispose);
      final projectRoot = harness.createTempProjectRoot('sample-project');
      const prdPath = 'docs/specs/demo/prd.md';
      const planPath = 'docs/specs/demo/plan.json';
      final storySpecs = {
        'items': [
          {
            'id': 'S02',
            'title': 'Second story',
            'spec_path': 'docs/specs/demo/s02-second-story.md',
            'dependencies': ['S03'],
            'status': 'pending',
            'risk': 'high',
          },
          {
            'id': 'S03',
            'title': 'Third story',
            'spec_path': 'docs/specs/demo/s03-third-story.md',
            'dependencies': <String>[],
            'status': 'in-progress',
          },
        ],
      };
      harness.writeProjectFile(projectRoot, prdPath, '# PRD\n');
      harness.writeProjectFile(projectRoot, planPath, '{}\n');
      for (final item in storySpecs['items']!) {
        harness.writeProjectFile(projectRoot, item['spec_path']! as String, '# ${item['title']}\n');
      }

      final outputs = await _extractDiscoverAndthenPlanOutputs(
        harness,
        projectRoot: projectRoot,
        payload: {
          'plan': planPath,
          'prd': prdPath,
          'story_specs': storySpecs,
          'run_scope': 'plan',
          'review_target': planPath,
        },
      );

      expect(outputs['plan'], planPath);
      expect(outputs['prd'], prdPath);
      expect(outputs['story_specs'], storySpecs);
      expect(outputs['run_scope'], 'plan');
      expect(outputs['review_target'], planPath);
    });

    test('extracts the outputs of a story start on a plan whose prd is null', () async {
      final harness = await ScenarioTaskHarness.create();
      addTearDown(harness.dispose);
      final projectRoot = harness.createTempProjectRoot('story-project');
      const planPath = 'docs/specs/demo/plan.json';
      const specPath = 'docs/specs/demo/s02-story.md';
      harness.writeProjectFile(projectRoot, planPath, '{}\n');
      harness.writeProjectFile(projectRoot, specPath, '# Story\n');
      final storySpecs = {
        'items': [
          {'id': 'S02', 'title': 'Story', 'spec_path': specPath, 'dependencies': <String>[]},
        ],
      };

      final outputs = await _extractDiscoverAndthenPlanOutputs(
        harness,
        projectRoot: projectRoot,
        payload: {
          'plan': planPath,
          'prd': '',
          'story_specs': storySpecs,
          'run_scope': 'story',
          'review_target': specPath,
        },
      );

      expect(outputs['plan'], planPath);
      expect(outputs['prd'], '');
      expect(outputs['story_specs'], storySpecs);
      expect(outputs['run_scope'], 'story');
      expect(outputs['review_target'], specPath);
    });
  });
}

Future<Map<String, dynamic>> _extractDiscoverAndthenPlanOutputs(
  ScenarioTaskHarness harness, {
  required String projectRoot,
  required Map<String, dynamic> payload,
}) async {
  final session = await harness.sessions.getOrCreateMainSession();
  final runId = 'run-discover-plan-${DateTime.now().microsecondsSinceEpoch}';
  final task = await harness.tasks.create(
    id: 'task-${DateTime.now().microsecondsSinceEpoch}',
    title: 'Discover',
    description: 'Discover',
    autoStart: true,
  );
  await harness.tasks.updateFields(task.id, sessionId: session.id, worktreeJson: {'path': projectRoot});
  await harness.seedEnvelopeOutputs(task.id, payload, workflowRunId: runId);
  final taskWithSession = (await harness.tasks.get(task.id))!;
  final extractor = harness.contextExtractor();
  return extractor.extract(_discoverStep, taskWithSession);
}
