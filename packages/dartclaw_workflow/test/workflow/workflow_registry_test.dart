import 'dart:async';
import 'dart:io';

import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinition,
        WorkflowDefinitionLoadException,
        WorkflowDefinitionParser,
        WorkflowDefinitionValidator,
        WorkflowRegistry,
        WorkflowSource,
        embeddedWorkflowAssets;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '_support/workflow_test_paths.dart';

WorkflowRegistry _makeRegistry({Logger? log, Set<String>? continuityProviders}) => WorkflowRegistry(
  parser: WorkflowDefinitionParser(),
  validator: WorkflowDefinitionValidator(),
  continuityProviders: continuityProviders,
  log: log,
);

/// A minimal valid workflow YAML for testing custom loading.
String _validCustomYaml(String name) =>
    '''
name: $name
description: Custom workflow for testing.
steps:
  - id: step1
    name: Step 1
    prompt: Do the thing.
''';

/// Invalid YAML (syntax error).
const _invalidYaml = 'name: : bad: yaml: {{{{';

/// Valid YAML but fails schema validation (empty steps list not representable
/// in YAML, so we use missing required 'description' field instead).
const _invalidSchemaYaml = '''
name: missing-description
steps:
  - id: step1
    name: Step 1
    prompt: Do the thing.
''';

/// Valid YAML with a warning-only validation issue.
/// This should load successfully with a warning but not be excluded.
String _warningsOnlyYaml(String name) =>
    '''
name: $name
description: Workflow with Codex advisory allowedTools.
steps:
  - id: implement
    name: Implement
    provider: codex
    allowedTools:
      - shell
      - file_read
      - file_write
    prompt: Do the thing.
''';

String _codexAllowedToolsWarningYaml(String name) =>
    '''
name: $name
description: Workflow with Codex advisory allowedTools.
steps:
  - id: implement
    name: Implement
    provider: codex
    allowedTools:
      - shell
      - file_read
      - file_write
    prompt: Do the thing.
''';

/// Valid YAML with a hard error (approval step as parallel – always an error).
const _approvalParallelErrorYaml = '''
name: approval-parallel-error
description: Workflow with parallel approval step.
steps:
  - id: gate
    name: Gate
    type: approval
    parallel: true
''';

void main() {
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_registry_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // ------------------------------------------------------------------
  // Built-in loading
  // ------------------------------------------------------------------
  group('built-in loading', () {
    test('listCustom() is empty after built-in loading only', () async {
      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      expect(registry.listCustom(), isEmpty);
    });

    test('getByName("implement-plan") returns the definition', () async {
      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      final def = registry.getByName('implement-plan');
      expect(def, isNotNull);
      expect(def!.name, equals('implement-plan'));
    });

    test('implement-plan leaves BRANCH empty so project resolution can infer the base ref', () async {
      final parser = WorkflowDefinitionParser();
      final implementPlan = await parser.parseFile(shippedWorkflowPath('implement-plan.yaml'));
      expect(
        implementPlan.variables['BRANCH']?.defaultValue,
        anyOf(isNull, isEmpty),
        reason: 'implement-plan should not hardcode main for workflow integration-branch creation',
      );

      final codeReview = await parser.parseFile(shippedWorkflowPath('code-review.yaml'));
      expect(codeReview.variables['BASE_BRANCH']?.defaultValue, 'main');
    });

    test('getByName("nonexistent") returns null', () async {
      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      expect(registry.getByName('nonexistent'), isNull);
    });

    test('getByName reloads a changed workflow source file', () async {
      final registry = _makeRegistry();
      final file = File(p.join(tempDir.path, 'hot.yaml'));
      file.writeAsStringSync(_validCustomYaml('hot-wf'));

      await registry.loadFromDirectory(tempDir.path, source: WorkflowSource.builtIn);
      expect(registry.getByName('hot-wf')?.description, 'Custom workflow for testing.');

      file.writeAsStringSync('''
name: hot-wf
description: Reloaded workflow for testing.
steps:
  - id: step1
    name: Step 1
    prompt: Do the thing.
''');

      expect(registry.getByName('hot-wf')?.description, 'Reloaded workflow for testing.');
      expect(registry.authoredYaml('hot-wf'), contains('Reloaded workflow for testing.'));
    });

    test('the built-in tier holds exactly implement-plan', () {
      final registry = _makeRegistry()..loadBuiltInAssets(embeddedWorkflowAssets);

      expect(registry.exclusions, isEmpty);
      expect(registry.listBuiltIns().map((d) => d.name).toSet(), {'implement-plan'});
      expect(registry.length, 1);
    });

    test('registers built-ins from an asset map with their authored text and no source path', () async {
      final shipped = {
        for (final entry in embeddedWorkflowAssets.entries)
          if (entry.key.startsWith('workflows/')) p.basenameWithoutExtension(entry.key): entry.value,
      };
      expect(shipped, isNotEmpty);
      File(p.join(tempDir.path, 'workflows', 'implement-plan.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync(_validCustomYaml('implement-plan'));

      final registry = _makeRegistry()
        ..loadBuiltInAssets({...embeddedWorkflowAssets, 'other/not-a-workflow.yaml': 'ignored'});

      expect(registry.exclusions, isEmpty);
      expect(registry.listBuiltIns().map((d) => d.name).toSet(), shipped.keys.toSet());
      // Resolves relative paths against tempDir as if it were the current directory, which is process-wide.
      IOOverrides.runZoned(() {
        expect(File(p.join('workflows', 'implement-plan.yaml')).existsSync(), isTrue);
        for (final MapEntry(key: name, value: yaml) in shipped.entries) {
          expect(registry.getByName(name)!.description, isNot('Custom workflow for testing.'));
          expect(registry.originOf(name)?.source, WorkflowSource.builtIn);
          expect(registry.authoredYaml(name), yaml, reason: name);
        }
      }, createFile: (path) => Zone.root.run(() => File(p.join(tempDir.path, path))));
    });

    test('originOf("implement-plan") returns WorkflowSource.builtIn', () async {
      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      expect(registry.originOf('implement-plan')?.source, equals(WorkflowSource.builtIn));
    });

    test('listSummaries() returns summary records without full step payloads', () async {
      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);

      final summaries = registry.listSummaries();
      final summary = summaries.single;
      expect(summary.description, isNotEmpty);
      expect(summary.stepCount, greaterThan(0));
      expect(summary.variables.containsKey('FEATURE'), isTrue);
    });

    test('logs one Codex allowedTools warning through the registry load path', () async {
      final file = File(p.join(tempDir.path, 'codex-policy.yaml'));
      file.writeAsStringSync(_codexAllowedToolsWarningYaml('codex-policy'));
      final logger = Logger('workflow-registry-test-codex-policy');
      final records = <LogRecord>[];
      final previousLevel = Logger.root.level;
      Logger.root.level = Level.ALL;
      final sub = Logger.root.onRecord.listen(records.add);
      addTearDown(() async {
        await sub.cancel();
        Logger.root.level = previousLevel;
      });

      final registry = _makeRegistry(log: logger);
      await registry.loadFromDirectory(tempDir.path);
      await pumpEventQueue();

      final policyWarnings = records
          .where(
            (record) =>
                record.level == Level.WARNING && record.message.contains('Codex CLI has no native tool allowlist'),
          )
          .toList(growable: false);
      expect(policyWarnings, hasLength(1));
      expect(policyWarnings.single.message, allOf(contains('codex-policy'), contains('implement')));
      expect(registry.getByName('codex-policy'), isNotNull);
    });

    test('shipped workflow YAMLs do not embed runtime budget policy', () async {
      final parser = WorkflowDefinitionParser();
      final defs = await Future.wait([
        parser.parseFile(shippedWorkflowPath('implement-plan.yaml')),
        parser.parseFile(shippedWorkflowPath('code-review.yaml')),
      ]);
      for (final def in defs) {
        expect(def.maxTokens, isNull, reason: '${def.name} must not embed a maxTokens budget policy');
      }
    });

    test('shipped workflows adopt the shared project/branch contract and direct specialist review routing', () async {
      final parser = WorkflowDefinitionParser();
      final implementPlan = await parser.parseFile(shippedWorkflowPath('implement-plan.yaml'));
      final codeReview = await parser.parseFile(shippedWorkflowPath('code-review.yaml'));

      void assertSkills(WorkflowDefinition def, List<String> required, List<String> forbidden) {
        final allSkills = def.steps.map((s) => s.skill).whereType<String>().toSet();
        for (final r in required) {
          expect(allSkills, contains(r), reason: '${def.name} must use skill $r');
        }
        for (final f in forbidden) {
          expect(allSkills, isNot(contains(f)), reason: '${def.name} must not use skill $f');
        }
      }

      // implement-plan takes an existing plan: no step authors or approves one.
      expect(implementPlan.variables.containsKey('BRANCH'), isTrue);
      expect(implementPlan.variables.containsKey('BASE_BRANCH'), isTrue);
      expect(implementPlan.gitStrategy, isNotNull);
      assertSkills(
        implementPlan,
        ['andthen:review', 'andthen:exec-plan', 'dartclaw:discover-andthen-plan'],
        ['andthen:plan', 'andthen:spec', 'andthen-review', 'andthen-plan'],
      );

      // code-review: PROJECT variable (not REPO), gitStrategy, canonical review skill.
      expect(codeReview.variables.containsKey('PROJECT'), isTrue);
      expect(codeReview.variables.containsKey('REPO'), isFalse);
      expect(codeReview.gitStrategy, isNotNull);
      assertSkills(codeReview, ['andthen:review'], ['andthen-review', 'dartclaw-review-code']);
    });

    test('code-review uses canonical andthen:review and forbids provider alias in YAML', () async {
      final parser = WorkflowDefinitionParser();
      final codeReview = await parser.parseFile(shippedWorkflowPath('code-review.yaml'));

      // Exactly two steps use andthen:review (initial review + re-review).
      final reviewSteps = codeReview.steps.where((s) => s.skill == 'andthen:review').toList();
      expect(reviewSteps.length, equals(2));
      expect(codeReview.steps.map((s) => s.skill), isNot(contains('andthen-review')));

      // No legacy multi-pass step IDs that pre-date the unified reviewer.
      final stepIds = codeReview.steps.map((s) => s.id).toSet();
      for (final legacy in [
        'extract-diff',
        'gather-context',
        'review-correctness',
        'review-security',
        'review-architecture',
      ]) {
        expect(stepIds, isNot(contains(legacy)));
      }
    });

    test('shipped workflows gate remediation loops on active review findings', () async {
      final parser = WorkflowDefinitionParser();
      final implementPlan = await parser.parseFile(shippedWorkflowPath('implement-plan.yaml'));
      final codeReview = await parser.parseFile(shippedWorkflowPath('code-review.yaml'));

      // No legacy verify-refine step in any shipped definition.
      for (final def in [implementPlan, codeReview]) {
        expect(def.steps.any((s) => s.id == 'verify-refine'), isFalse);
      }

      // implement-plan runs a code review and an architecture review, each
      // under its own keys; the loop runs while either gates.
      final planRemLoop = implementPlan.loops.singleWhere((l) => l.id == 'remediation-loop');
      expect(
        planRemLoop.entryGate,
        'plan-review.gating_findings_count > 0 || architecture-review.gating_findings_count > 0',
      );
      expect(
        planRemLoop.exitGate,
        'plan-review.gating_findings_count == 0 && architecture-review.gating_findings_count == 0',
      );

      // code-review remediation loop: entryGate on review-code.
      final codeRemLoop = codeReview.loops.firstWhere((l) => l.entryGate?.contains('review-code') ?? false);
      expect(codeRemLoop.entryGate, contains('review-code.gating_findings_count > 0'));
      expect(codeRemLoop.exitGate, contains('re-review.gating_findings_count == 0'));
    });
  });

  // ------------------------------------------------------------------
  // Custom discovery
  // ------------------------------------------------------------------
  group('loadFromDirectory()', () {
    test('starting points load and validate through the registry', () async {
      final registry = _makeRegistry();

      await registry.loadFromDirectory(startingPointsDir());

      expect(registry.exclusions, isEmpty);
      expect(registry.listCustom().map((workflow) => workflow.name).toSet(), {'code-review', 'propose-improvements'});
    });

    test('committed maintainer workflows parse and validate', () async {
      final registry = _makeRegistry();
      final directory = p.join(workflowRepositoryRoot(), '.dartclaw', 'workflows', 'custom');

      await registry.loadFromDirectory(directory);

      expect(registry.exclusions, isEmpty);
      expect(registry.listCustom().map((workflow) => workflow.name).toSet(), {
        'implement-plan-multi-agent',
        'multi-agent-review',
      });
    });

    test('valid custom .yaml is loaded and available via getByName()', () async {
      File(p.join(tempDir.path, 'my-workflow.yaml')).writeAsStringSync(_validCustomYaml('my-workflow'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.getByName('my-workflow'), isNotNull);
    });

    test('listCustom() returns custom definitions', () async {
      File(p.join(tempDir.path, 'custom.yaml')).writeAsStringSync(_validCustomYaml('custom'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.listCustom(), hasLength(1));
      expect(registry.listCustom().first.name, equals('custom'));
    });

    test('originOf(customName) returns WorkflowSource.instance', () async {
      File(p.join(tempDir.path, 'my-custom.yaml')).writeAsStringSync(_validCustomYaml('my-custom'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.originOf('my-custom')?.source, equals(WorkflowSource.instance));
    });

    test('directory with no .yaml files results in no custom workflows', () async {
      File(p.join(tempDir.path, 'readme.txt')).writeAsStringSync('hello');

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.listCustom(), isEmpty);
    });

    test('non-existent directory is silently skipped (no error)', () async {
      final registry = _makeRegistry();
      expect(() => registry.loadFromDirectory(p.join(tempDir.path, 'nonexistent')), returnsNormally);
      await registry.loadFromDirectory(p.join(tempDir.path, 'nonexistent'));
      expect(registry.length, equals(0));
    });

    test('.txt files are ignored', () async {
      File(p.join(tempDir.path, 'workflow.txt')).writeAsStringSync(_validCustomYaml('text-file'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.length, equals(0));
    });

    test('subdirectories are not traversed (non-recursive)', () async {
      final subdir = Directory(p.join(tempDir.path, 'subdir'))..createSync();
      File(p.join(subdir.path, 'nested.yaml')).writeAsStringSync(_validCustomYaml('nested'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.getByName('nested'), isNull);
    });

    test('deprecated legacy directory loads workflows and warns once', () async {
      File(p.join(tempDir.path, 'legacy.yaml')).writeAsStringSync(_validCustomYaml('legacy'));
      final logger = Logger('test.workflow_registry.legacy_warning');
      final records = <LogRecord>[];
      final sub = logger.onRecord.listen(records.add);
      addTearDown(sub.cancel);

      final registry = _makeRegistry(log: logger);
      await registry.loadFromDeprecatedLegacyDirectory(
        tempDir.path,
        replacementDirectory: p.join(tempDir.path, 'workflows', 'custom'),
      );

      expect(registry.getByName('legacy'), isNotNull);
      final warnings = records
          .where(
            (record) =>
                record.level == Level.WARNING &&
                record.message.toLowerCase().contains('deprecated') &&
                record.message.contains('workflows/custom'),
          )
          .toList();
      expect(warnings, hasLength(1));
    });

    test('deprecated legacy directory does not warn when no top-level yaml files load', () async {
      Directory(p.join(tempDir.path, 'built-in')).createSync();
      Directory(p.join(tempDir.path, 'custom')).createSync();
      final logger = Logger('test.workflow_registry.legacy_empty');
      final records = <LogRecord>[];
      final sub = logger.onRecord.listen(records.add);
      addTearDown(sub.cancel);

      final registry = _makeRegistry(log: logger);
      await registry.loadFromDeprecatedLegacyDirectory(
        tempDir.path,
        replacementDirectory: p.join(tempDir.path, 'workflows', 'custom'),
      );

      expect(registry.listCustom(), isEmpty);
      expect(records.where((record) => record.level == Level.WARNING), isEmpty);
    });
  });

  // ------------------------------------------------------------------
  // Validation and error handling
  // ------------------------------------------------------------------
  group('validation and error handling', () {
    test('invalid YAML syntax: workflow excluded, no exception', () async {
      File(p.join(tempDir.path, 'bad-syntax.yaml')).writeAsStringSync(_invalidYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.length, equals(0));
    });

    test('schema validation failure: workflow excluded, no exception', () async {
      File(p.join(tempDir.path, 'bad-schema.yaml')).writeAsStringSync(_invalidSchemaYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.length, equals(0));
    });

    test('mix of valid and invalid: valid loaded, invalid excluded', () async {
      File(p.join(tempDir.path, 'valid.yaml')).writeAsStringSync(_validCustomYaml('valid-wf'));
      File(p.join(tempDir.path, 'bad.yaml')).writeAsStringSync(_invalidYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.length, equals(1));
      expect(registry.getByName('valid-wf'), isNotNull);
    });

    test('wrong-shaped YAML values are excluded without aborting sibling loading', () async {
      File(p.join(tempDir.path, 'valid.yaml')).writeAsStringSync(_validCustomYaml('valid-wf'));
      File(p.join(tempDir.path, 'wrong-shaped.yaml')).writeAsStringSync('''
name: wrong-shaped
description: Wrong-shaped workflow
steps:
  - id: review
    name: Review
    prompt: Review it.
    outputs:
      result:
        format: [json]
''');

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.length, equals(1));
      expect(registry.getByName('valid-wf'), isNotNull);
      expect(registry.getByName('wrong-shaped'), isNull);
    });

    test('exclusions records validation failures with the parsed name', () async {
      final badPath = p.join(tempDir.path, 'approval-parallel.yaml');
      File(badPath).writeAsStringSync(_approvalParallelErrorYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.exclusions, hasLength(1));
      final excl = registry.exclusions.single;
      expect(excl.sourcePath, badPath);
      expect(excl.workflowName, 'approval-parallel-error');
      expect(excl.errors, isNotEmpty);
    });

    test('exclusions records parse failures with no workflowName', () async {
      final badPath = p.join(tempDir.path, 'bad-syntax.yaml');
      File(badPath).writeAsStringSync(_invalidYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.exclusions, hasLength(1));
      final excl = registry.exclusions.single;
      expect(excl.sourcePath, badPath);
      expect(excl.workflowName, isNull);
      expect(excl.errors.single, contains('invalid YAML'));
    });

    test('exclusions stays empty when all workflows load cleanly', () async {
      File(p.join(tempDir.path, 'valid.yaml')).writeAsStringSync(_validCustomYaml('valid-wf'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.exclusions, isEmpty);
    });

    test('reloading a directory drops exclusions for files that now load cleanly', () async {
      final yaml = File(p.join(tempDir.path, 'flaky.yaml'))..writeAsStringSync(_approvalParallelErrorYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);
      expect(registry.exclusions, hasLength(1));

      // Replace with a valid YAML; reload the same directory.
      yaml.writeAsStringSync(_validCustomYaml('approval-parallel-error'));
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.exclusions, isEmpty, reason: 'fixed file must not linger as a stale exclusion');
      expect(registry.getByName('approval-parallel-error'), isNotNull);
    });

    test('reload drops exclusions when caller passes a relative directory path', () async {
      final yaml = File(p.join(tempDir.path, 'flaky.yaml'))..writeAsStringSync(_approvalParallelErrorYaml);

      // Compute the relative path from the current cwd to tempDir so we can
      // pass it through loadFromDirectory unchanged. p.canonicalize on both
      // sides should normalize record + cleanup forms to the same absolute.
      final relativeDir = p.relative(tempDir.path);
      final registry = _makeRegistry();
      await registry.loadFromDirectory(relativeDir);
      expect(registry.exclusions, hasLength(1));

      yaml.writeAsStringSync(_validCustomYaml('approval-parallel-error'));
      await registry.loadFromDirectory(relativeDir);

      expect(registry.exclusions, isEmpty, reason: 'relative-path reload must drop the now-fixed entry');
    });

    test('reloading does not drop exclusions from other directories', () async {
      final dirA = Directory(p.join(tempDir.path, 'a'))..createSync();
      final dirB = Directory(p.join(tempDir.path, 'b'))..createSync();
      File(p.join(dirA.path, 'bad.yaml')).writeAsStringSync(_approvalParallelErrorYaml);
      File(p.join(dirB.path, 'bad.yaml')).writeAsStringSync(_approvalParallelErrorYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(dirA.path);
      await registry.loadFromDirectory(dirB.path);
      expect(registry.exclusions, hasLength(2));

      // Reloading dirA must keep dirB's exclusion intact.
      await registry.loadFromDirectory(dirA.path);
      expect(registry.exclusions, hasLength(2));
      expect(registry.exclusions.map((e) => p.dirname(e.sourcePath)).toSet(), {dirA.absolute.path, dirB.absolute.path});
    });
  });

  // ------------------------------------------------------------------
  // Name collision
  // ------------------------------------------------------------------
  group('name collision', () {
    test('custom with a built-in name replaces the built-in', () async {
      File(p.join(tempDir.path, 'implement-plan.yaml')).writeAsStringSync(_validCustomYaml('implement-plan'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.originOf('implement-plan')?.source, equals(WorkflowSource.instance));
      expect(registry.getByName('implement-plan')!.description, 'Custom workflow for testing.');
      expect(registry.length, equals(1));
      expect(registry.listBuiltIns(), isEmpty);
    });

    test('a built-in loaded after a custom of the same name does not replace it', () async {
      File(p.join(tempDir.path, 'implement-plan.yaml')).writeAsStringSync(_validCustomYaml('implement-plan'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);

      expect(registry.originOf('implement-plan')?.source, equals(WorkflowSource.instance));
      expect(registry.getByName('implement-plan')!.description, 'Custom workflow for testing.');
      expect(registry.length, equals(1));
    });

    test('two custom workflows with same name: last loaded wins', () async {
      final dir1 = Directory(p.join(tempDir.path, 'dir1'))..createSync();
      final dir2 = Directory(p.join(tempDir.path, 'dir2'))..createSync();
      File(p.join(dir1.path, 'wf.yaml')).writeAsStringSync(_validCustomYaml('my-wf'));
      File(p.join(dir2.path, 'wf.yaml')).writeAsStringSync(_validCustomYaml('my-wf'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(dir1.path);
      await registry.loadFromDirectory(dir2.path);

      // Loaded, last-wins – only 1 entry with the name
      expect(registry.getByName('my-wf'), isNotNull);
      expect(registry.length, equals(1));
    });

    test('custom with unique name alongside built-in workflows: both available', () async {
      File(p.join(tempDir.path, 'unique-wf.yaml')).writeAsStringSync(_validCustomYaml('unique-wf'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.getByName('unique-wf'), isNotNull);
      expect(registry.getByName('implement-plan'), isNotNull);
      expect(registry.length, equals(2));
    });
  });

  // ------------------------------------------------------------------
  // Project scope
  // ------------------------------------------------------------------
  group('project scope', () {
    late Directory alphaDir;
    late Directory betaDir;

    setUp(() {
      alphaDir = Directory(p.join(tempDir.path, 'alpha'))..createSync();
      betaDir = Directory(p.join(tempDir.path, 'beta'))..createSync();
    });

    Future<WorkflowRegistry> loadWithProjects() async {
      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      await registry.loadFromDirectory(alphaDir.path, projectId: 'alpha');
      await registry.loadFromDirectory(betaDir.path, projectId: 'beta');
      return registry;
    }

    test("a project's definition replaces the built-in for that project's runs only", () async {
      File(p.join(alphaDir.path, 'implement-plan.yaml')).writeAsStringSync(_validCustomYaml('implement-plan'));
      final registry = await loadWithProjects();

      final builtIn = registry.getByName('implement-plan')!;
      expect(builtIn.description, isNot('Custom workflow for testing.'));
      expect(registry.getByName('implement-plan', projectId: 'alpha')!.description, 'Custom workflow for testing.');
      expect(registry.getByName('implement-plan', projectId: 'beta'), same(builtIn));
      expect(registry.originOf('implement-plan')?.source, WorkflowSource.builtIn);
      expect(registry.originOf('implement-plan', projectId: 'alpha')?.source, WorkflowSource.project);
    });

    test("a project's own workflow is not resolvable for another project or for none", () async {
      File(p.join(alphaDir.path, 'deploy.yaml')).writeAsStringSync(_validCustomYaml('deploy'));
      final registry = await loadWithProjects();

      expect(registry.getByName('deploy', projectId: 'alpha'), isNotNull);
      expect(registry.getByName('deploy', projectId: 'beta'), isNull);
      expect(registry.getByName('deploy'), isNull);
      expect(registry.length, equals(1));
    });

    test('two projects keep their own definition of the same name', () async {
      File(p.join(alphaDir.path, 'deploy.yaml')).writeAsStringSync(_validCustomYaml('deploy'));
      File(p.join(betaDir.path, 'deploy.yaml'))
          .writeAsStringSync(_validCustomYaml('deploy').replaceFirst('Custom workflow for testing.', 'Beta deploy.'));
      final registry = await loadWithProjects();

      expect(registry.getByName('deploy', projectId: 'alpha')!.description, 'Custom workflow for testing.');
      expect(registry.getByName('deploy', projectId: 'beta')!.description, 'Beta deploy.');
    });

    test('an unknown project resolves the shared definitions', () async {
      final registry = await loadWithProjects();

      expect(registry.getByName('implement-plan', projectId: 'gamma'), same(registry.getByName('implement-plan')));
    });

    test('listAll(projectId:) is what a run for that project can resolve', () async {
      File(p.join(alphaDir.path, 'implement-plan.yaml')).writeAsStringSync(_validCustomYaml('implement-plan'));
      File(p.join(alphaDir.path, 'deploy.yaml')).writeAsStringSync(_validCustomYaml('deploy'));
      final registry = await loadWithProjects();

      expect(registry.listAll(), hasLength(1));
      final alpha = registry.listAll(projectId: 'alpha');
      expect(alpha.map((d) => d.name), unorderedEquals([...registry.listAll().map((d) => d.name), 'deploy']));
      expect(alpha.singleWhere((d) => d.name == 'implement-plan').description, 'Custom workflow for testing.');
    });

    test('listSummaries() names the project of each project definition', () async {
      File(p.join(alphaDir.path, 'implement-plan.yaml')).writeAsStringSync(_validCustomYaml('implement-plan'));
      final registry = await loadWithProjects();

      final summaries = registry.listSummaries().where((s) => s.name == 'implement-plan').toList();
      expect(summaries.map((s) => s.projectId), [null, 'alpha']);
      expect(summaries.last.description, 'Custom workflow for testing.');
    });

    test('authoredYaml and source reload follow the project definition', () async {
      final file = File(p.join(alphaDir.path, 'deploy.yaml'))..writeAsStringSync(_validCustomYaml('deploy'));
      final registry = await loadWithProjects();

      expect(registry.authoredYaml('deploy', projectId: 'alpha'), file.readAsStringSync());
      expect(registry.authoredYaml('deploy'), isNull);

      file.writeAsStringSync(_validCustomYaml('deploy').replaceFirst('Custom workflow for testing.', 'Edited.'));
      expect(registry.getByName('deploy', projectId: 'alpha')!.description, 'Edited.');
    });

    group("a project's definition that fails to load refuses that project's lookup", () {
      // Refused on every lookup, for that project only.
      void expectRefused(WorkflowRegistry registry, File file, String error) {
        for (final lookup in [registry.getByName, registry.authoredYaml, registry.originOf]) {
          expect(
            () => lookup('implement-plan', projectId: 'alpha'),
            throwsA(
              isA<WorkflowDefinitionLoadException>()
                  .having((e) => e.projectId, 'projectId', 'alpha')
                  .having((e) => e.path, 'path', file.path)
                  .having((e) => e.errors.join('\n'), 'errors', contains(error))
                  .having((e) => e.message, 'message', allOf(contains(file.path), contains(error))),
            ),
          );
        }
        expect(registry.originOf('implement-plan', projectId: 'beta')?.source, WorkflowSource.builtIn);
        expect(registry.originOf('implement-plan')?.source, WorkflowSource.builtIn);
        expect(registry.getByName('nope', projectId: 'alpha'), isNull);
        expect(registry.listSummaries().where((s) => s.projectId == 'alpha'), isEmpty);
      }

      final broken = {
        'invalid YAML': (_invalidYaml, 'invalid YAML'),
        'a validation error': (
          _approvalParallelErrorYaml.replaceFirst('approval-parallel-error', 'implement-plan'),
          'parallel',
        ),
      };
      for (final MapEntry(key: label, value: (yaml, error)) in broken.entries) {
        test('$label at load, until the file is fixed', () async {
          final file = File(p.join(alphaDir.path, 'implement-plan.yaml'))..writeAsStringSync(yaml);
          final registry = await loadWithProjects();
          expectRefused(registry, file, error);

          file.writeAsStringSync(_validCustomYaml('implement-plan'));
          expect(registry.originOf('implement-plan', projectId: 'alpha')?.path, file.path);
          expect(registry.exclusions, isEmpty);
        });

        test('$label after an edit, until the file is removed', () async {
          // The file name says nothing about the workflow, so only the name it
          // loaded under can match the failure.
          final file = File(p.join(alphaDir.path, 'ours.yaml'))..writeAsStringSync(_validCustomYaml('implement-plan'));
          final registry = await loadWithProjects();
          expect(registry.originOf('implement-plan', projectId: 'alpha')?.source, WorkflowSource.project);

          file.writeAsStringSync(yaml);
          expectRefused(registry, file, error);

          file.deleteSync();
          expect(registry.originOf('implement-plan', projectId: 'alpha')?.source, WorkflowSource.builtIn);
        });
      }

      test('a field error at load, by the name the file declares', () async {
        final file = File(p.join(alphaDir.path, 'ours.yaml'))
          ..writeAsStringSync('${_validCustomYaml('implement-plan')}\nstep_defaults: []\n');
        final registry = await loadWithProjects();

        expectRefused(registry, file, 'step_defaults');
      });

      test('an unreadable file that is the only one of its project', () async {
        final file = File(p.join(alphaDir.path, 'implement-plan.yaml'))..writeAsBytesSync([0xff, 0xfe, 0xfd]);
        final registry = await loadWithProjects();

        expectRefused(registry, file, 'file read error');
      });

      test('an instance definition that fails to load keeps the built-in', () async {
        final instanceDir = Directory(p.join(tempDir.path, 'instance'))..createSync();
        File(p.join(instanceDir.path, 'implement-plan.yaml')).writeAsStringSync(_invalidYaml);
        final registry = await loadWithProjects();
        await registry.loadFromDirectory(instanceDir.path);

        expect(registry.originOf('implement-plan', projectId: 'alpha')?.source, WorkflowSource.builtIn);
      });
    });
  });

  // ------------------------------------------------------------------
  // Integration: built-in + custom combined
  // ------------------------------------------------------------------
  group('integration: built-in + custom', () {
    test('listAll() includes both built-in and custom definitions', () async {
      File(p.join(tempDir.path, 'custom-a.yaml')).writeAsStringSync(_validCustomYaml('custom-a'));
      File(p.join(tempDir.path, 'custom-b.yaml')).writeAsStringSync(_validCustomYaml('custom-b'));
      File(p.join(tempDir.path, 'broken.yaml')).writeAsStringSync(_invalidYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(workflowDefinitionsDir(), source: WorkflowSource.builtIn);
      await registry.loadFromDirectory(tempDir.path);

      // 1 built-in + 2 valid custom (broken excluded)
      expect(registry.length, equals(3));
      expect(registry.listBuiltIns(), hasLength(1));
      expect(registry.listCustom(), hasLength(2));
      expect(registry.listAll(), hasLength(3));
    });
  });

  // ------------------------------------------------------------------
  // warnings-only and hard-error registry behavior
  // ------------------------------------------------------------------
  group('warnings-only loading', () {
    test('warnings-only custom workflow is registered and listable', () async {
      File(p.join(tempDir.path, 'warn-wf.yaml')).writeAsStringSync(_warningsOnlyYaml('warn-wf'));

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      // Warnings-only definition should still be registered.
      expect(registry.getByName('warn-wf'), isNotNull);
      expect(registry.listCustom(), hasLength(1));
    });

    test('hard-error workflow is excluded even if warnings also present', () async {
      File(p.join(tempDir.path, 'error-wf.yaml')).writeAsStringSync(_approvalParallelErrorYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      // Error-only definition must be excluded.
      expect(registry.getByName('approval-parallel-error'), isNull);
      expect(registry.length, equals(0));
    });

    test('warnings-only workflow and erroring workflow: only warnings-only loads', () async {
      File(p.join(tempDir.path, 'warn-wf.yaml')).writeAsStringSync(_warningsOnlyYaml('warn-wf'));
      File(p.join(tempDir.path, 'error-wf.yaml')).writeAsStringSync(_approvalParallelErrorYaml);

      final registry = _makeRegistry();
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.getByName('warn-wf'), isNotNull);
      expect(registry.getByName('approval-parallel-error'), isNull);
      expect(registry.length, equals(1));
    });
  });

  // ------------------------------------------------------------------
  // TI06 continuity-provider capability flow
  // ------------------------------------------------------------------
  group('continuity-provider capability validation', () {
    const continueSessionYaml = '''
name: continue-session-wf
description: Workflow using continueSession.
steps:
  - id: s1
    name: Step 1
    prompt: Do research.
  - id: s2
    name: Step 2
    prompt: Follow up.
    continueSession: true
    provider: claude
''';

    test('continueSession fixture excluded when provider set excludes the provider', () async {
      File(p.join(tempDir.path, 'cont-wf.yaml')).writeAsStringSync(continueSessionYaml);

      // Registry with empty continuityProviders set – claude not supported.
      final registry = WorkflowRegistry(
        parser: WorkflowDefinitionParser(),
        validator: WorkflowDefinitionValidator(),
        continuityProviders: const {},
      );
      await registry.loadFromDirectory(tempDir.path);

      // Should be excluded because claude not in continuityProviders.
      expect(registry.getByName('continue-session-wf'), isNull);
    });

    test('continueSession fixture passes when provider set includes the provider', () async {
      File(p.join(tempDir.path, 'cont-wf.yaml')).writeAsStringSync(continueSessionYaml);

      // Registry with claude in continuityProviders – supported.
      final registry = WorkflowRegistry(
        parser: WorkflowDefinitionParser(),
        validator: WorkflowDefinitionValidator(),
        continuityProviders: const {'claude'},
      );
      await registry.loadFromDirectory(tempDir.path);

      expect(registry.getByName('continue-session-wf'), isNotNull);
    });
  });
}
