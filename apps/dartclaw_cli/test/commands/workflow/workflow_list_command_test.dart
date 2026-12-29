import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_list_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show embeddedWorkflowAssets;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tempDir;

  group('WorkflowListCommand', () {
    late List<String> output;
    late WorkflowListCommand command;
    late CommandRunner<void> runner;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('workflow_list_command_test_');
      output = <String>[];
      final config = DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
      command = WorkflowListCommand(config: config, writeLine: output.add);
      runner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(command);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('has --json flag', () {
      expect(command.argParser.options.containsKey('json'), isTrue);
    });

    test('accepts --standalone for workflow command parity', () {
      expect(command.argParser.options.containsKey('standalone'), isTrue);
    });

    test('default output is tabular with the built-in workflow', () async {
      await runner.run(['list']);

      expect(output, isNotEmpty);
      // Should contain the header
      final joined = output.join('\n');
      expect(joined, contains('Available workflows:'));
      expect(joined, contains('NAME'));
      expect(joined, contains('STEPS'));
      expect(joined, contains('SOURCE'));
      expect(joined, contains('DESCRIPTION'));
      expect(joined, contains('Total:'));
      expect(joined, contains('builtIn'));
    });

    test('human output names each workflow\'s required variables', () async {
      await runner.run(['list']);

      expect(output.join('\n'), contains('VARIABLES'));
      final plan = output.singleWhere((line) => line.trimLeft().startsWith('implement-plan '));
      expect(plan.trim().split(RegExp(r'\s{2,}'))[3], 'FEATURE');
    });

    test('--json output is unchanged by the human variables column', () async {
      await runner.run(['list', '--json']);

      // The human-only column must not leak into the machine output.
      expect(output.first, isNot(contains('VARIABLES')));
      final entries = (jsonDecode(output.first) as List<dynamic>).cast<Map<String, dynamic>>();
      final plan = entries.single;
      expect(plan['name'], 'implement-plan');
      final variables = plan['variables'] as Map<String, dynamic>;
      expect(
        [
          for (final MapEntry(:key, :value) in variables.entries)
            if ((value as Map)['required'] == true) key,
        ],
        ['FEATURE'],
      );
    });

    test('json output is valid JSON array', () async {
      await runner.run(['list', '--json']);

      expect(output, hasLength(1));
      final decoded = output.first;
      // Should be parseable JSON array
      expect(decoded.trim(), startsWith('['));
      expect(decoded.trim(), endsWith(']'));
      final list = jsonDecode(decoded) as List<dynamic>;
      expect(list.first['source'], 'builtIn');
    });

    test('json output contains workflow fields', () async {
      await runner.run(['list', '--json']);

      expect(output, hasLength(1));
      expect(output.first, contains('"name"'));
      expect(output.first, contains('"description"'));
      expect(output.first, contains('"stepCount"'));
      expect(output.first, contains('"source"'));
    });

    test('a custom definition replaces the built-in of its name, and a project lists its own', () async {
      String planYaml(String description) =>
          'name: implement-plan\ndescription: $description\nsteps:\n  - id: work\n    name: Work\n    prompt: Do the work.\n';
      final customDir = Directory(p.join(tempDir.path, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(customDir.path, 'implement-plan.yaml')).writeAsStringSync(planYaml('Our plan run'));
      final projectDir = Directory(p.join(tempDir.path, 'alpha-repo'));
      Directory(p.join(projectDir.path, 'workflows')).createSync(recursive: true);
      File(p.join(projectDir.path, 'workflows', 'implement-plan.yaml')).writeAsStringSync(planYaml('Alpha plan run'));
      final config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path),
        projects: ProjectConfig(
          definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectDir.path)},
        ),
      );
      CommandRunner<void> listRunner() =>
          CommandRunner<void>('dartclaw', 'DartClaw CLI')
            ..addCommand(WorkflowListCommand(config: config, writeLine: output.add));

      await listRunner().run(['list', '--json']);
      final entries = (jsonDecode(output.single) as List<dynamic>).cast<Map<String, dynamic>>();

      expect(
        [for (final e in entries) (e['name'], e['source'], e['project'], e['description'])],
        [
          ('implement-plan', 'instance', null, 'Our plan run'),
          ('implement-plan', 'project', 'alpha', 'Alpha plan run'),
        ],
      );

      output.clear();
      await listRunner().run(['list']);
      expect(output.where((line) => line.contains('implement-plan')).last, contains('project:alpha'));
    });

    test('the built-in row reports the builtIn source and nothing is written', () async {
      String yaml(String name) =>
          'name: $name\ndescription: Our own\nsteps:\n  - id: work\n    name: Work\n    prompt: Do the work.\n';
      final customDir = Directory(p.join(tempDir.path, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(customDir.path, 'ours.yaml')).writeAsStringSync(yaml('ours'));
      final projectWorkflows = Directory(p.join(tempDir.path, 'alpha-repo', 'workflows'))..createSync(recursive: true);
      File(p.join(projectWorkflows.path, 'alpha-flow.yaml')).writeAsStringSync(yaml('alpha-flow'));
      final config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path),
        projects: ProjectConfig(
          definitions: {'alpha': ProjectDefinition(id: 'alpha', localPath: projectWorkflows.parent.path)},
        ),
      );
      final filesBefore = _listing(tempDir);
      final errors = <String>[];
      CommandRunner<void> binaryRunner() => CommandRunner<void>('dartclaw', 'DartClaw CLI')
        ..addCommand(
          WorkflowListCommand(
            config: config,
            writeLine: output.add,
            stderrLine: errors.add,
            candidateRootsForTesting: const [],
          ),
        );

      await binaryRunner().run(['list', '--standalone']);

      final sourceColumn = output.firstWhere((line) => line.contains('SOURCE')).indexOf('SOURCE');
      String sourceOf(String name) =>
          output.singleWhere((line) => line.startsWith('  $name ')).substring(sourceColumn).split(' ').first;
      expect(sourceOf('implement-plan'), 'builtIn');
      expect(sourceOf('ours'), 'instance');
      expect(sourceOf('alpha-flow'), 'project:alpha');
      expect(output, contains('Total: 3 workflows (1 builtIn, 1 instance, 1 project)'));

      output.clear();
      await binaryRunner().run(['list', '--standalone', '--json']);

      final entries = (jsonDecode(output.single) as List<dynamic>).cast<Map<String, dynamic>>();
      expect(
        {for (final entry in entries) entry['name']: (entry['source'], entry['project'])},
        {'implement-plan': ('builtIn', null), 'ours': ('instance', null), 'alpha-flow': ('project', 'alpha')},
      );
      expect(errors, isEmpty);
      expect(_listing(tempDir), filesBefore);
    });

    test('a retired built-in directory is reported on stderr and --json stays parseable', () async {
      final retiredDir = Directory(p.join(tempDir.path, 'workflows', 'built-in'))..createSync(recursive: true);
      final shipped = embeddedWorkflowAssets['workflows/implement-plan.yaml']!;
      final edited = shipped.replaceFirst('Implement an existing AndThen plan', 'Hand-edited copy');
      expect(edited, isNot(shipped));
      final editedFile = File(p.join(retiredDir.path, 'implement-plan.yaml'))..writeAsStringSync(edited);
      final markerFile = File(p.join(retiredDir.path, '.dartclaw-managed.json'))..writeAsStringSync('{}');
      final errors = <String>[];
      CommandRunner<void> listRunner() => CommandRunner<void>('dartclaw', 'DartClaw CLI')
        ..addCommand(
          WorkflowListCommand(
            config: DartclawConfig(server: ServerConfig(dataDir: tempDir.path)),
            writeLine: output.add,
            stderrLine: errors.add,
            candidateRootsForTesting: const [],
          ),
        );

      await listRunner().run(['list', '--json']);

      final entries = (jsonDecode(output.single) as List<dynamic>).cast<Map<String, dynamic>>();
      final plan = entries.singleWhere((entry) => entry['name'] == 'implement-plan');
      expect(plan['source'], 'builtIn');
      expect(plan['description'], startsWith('Implement an existing AndThen plan'));
      expect(
        errors.single,
        allOf(
          contains(retiredDir.path),
          contains('no longer read'),
          contains("project's workflows/"),
          contains(p.join(tempDir.path, 'workflows', 'custom')),
        ),
      );
      expect(editedFile.readAsStringSync(), edited);
      expect(markerFile.readAsStringSync(), '{}');

      errors.clear();
      await listRunner().run(['list', '--json']);

      expect(errors, isEmpty);
    });

    test('summary line shows built-in count', () async {
      await runner.run(['list']);

      final totalLine = output.lastWhere((l) => l.contains('Total:'));
      expect(totalLine, contains('builtIn'));
    });

    test('lists custom workflows from the canonical data-dir workflows custom folder', () async {
      final workflowsDir = Directory(p.join(tempDir.path, 'workflows', 'custom'))..createSync(recursive: true);
      File(p.join(workflowsDir.path, 'my-review.yaml')).writeAsStringSync('''
name: my-review
description: Canonical custom workflow
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'ok\\n'
''');

      await runner.run(['list', '--standalone']);

      expect(output.join('\n'), contains('my-review'));
    });

    test('lists legacy custom workflows placed directly under data-dir workflows', () async {
      final workflowsDir = Directory(p.join(tempDir.path, 'workflows'))..createSync(recursive: true);
      File(p.join(workflowsDir.path, 'my-review.yaml')).writeAsStringSync('''
name: my-review
description: Direct data-dir workflow
steps:
  - id: shell-check
    name: Shell Check
    type: bash
    prompt: |
      printf 'ok\\n'
''');

      await runner.run(['list', '--standalone']);

      expect(output.join('\n'), contains('my-review'));
    });

    test('uses embedded workflows when no source checkout exists', () async {
      final installedOutput = <String>[];
      final installedCommand = WorkflowListCommand(
        config: DartclawConfig(server: ServerConfig(dataDir: tempDir.path)),
        writeLine: installedOutput.add,
        candidateRootsForTesting: const [],
      );
      final installedRunner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(installedCommand);

      await installedRunner.run(['list']);

      final joined = installedOutput.join('\n');
      expect(joined, contains('implement-plan'));
      expect(joined, contains('builtIn'));
    });
  });
}

List<String> _listing(Directory directory) =>
    [for (final entity in directory.listSync(recursive: true)) entity.path]..sort();
