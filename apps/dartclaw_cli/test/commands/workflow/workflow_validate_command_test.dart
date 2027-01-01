import 'dart:io';
import 'dart:isolate';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/config_loader.dart' show ConfigLoadException;
import 'package:dartclaw_cli/src/commands/workflow/workflow_validate_command.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show dartclawVersion;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show PluginState, SkillIntrospector;
import 'package:dartclaw_workflow/testing.dart' show FakeSkillIntrospector;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// An introspector whose probe cannot start.
final class _UnavailableSkillIntrospector implements SkillIntrospector {
  @override
  Future<Set<String>> listAvailable({
    required String provider,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async => throw ProcessException(provider, const []);

  @override
  Future<PluginState> pluginState({
    required String provider,
    required String pluginId,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async => throw ProcessException(provider, const []);
}

const _skillStepYaml = '''
name: skill-workflow
description: Workflow with a skill step.
steps:
  - id: review
    name: Review
    skill: andthen:reveiw
    provider: claude
''';

const _validYaml = '''
name: test-workflow
description: A valid test workflow.
steps:
  - id: step1
    name: Step 1
    prompt: Do the thing.
''';

const _warningsOnlyYaml = '''
name: warning-workflow
description: Workflow with a soft validation warning.
steps:
  - id: work
    name: Work
    prompt: Do the thing.
  - id: approval-loop
    name: Approval Loop
    type: loop
    maxIterations: 3
    exitGate: "work.done == true"
    steps:
      - id: gate
        name: Gate
        type: approval
        prompt: Approve to continue.
''';

const _validationErrorYaml = '''
name: error-workflow
description: Workflow with a hard error.
steps:
  - id: gate
    name: Gate
    type: approval
    parallel: true
''';

const _malformedYaml = 'name: : bad: yaml: {{{{';

const _missingDescriptionYaml = '''
name: missing-description
steps:
  - id: step1
    name: Step 1
    prompt: Do the thing.
''';

const _continuedSessionYaml = '''
name: continue-session-workflow
description: Workflow using continueSession with claude.
steps:
  - id: step1
    name: Step 1
    prompt: Do the thing.
  - id: step2
    name: Step 2
    prompt: Follow up.
    continueSession: true
    provider: claude
''';

const _executorRoleYaml = '''
name: executor-workflow
description: Workflow whose step takes its provider from the executor role.
steps:
  - id: implement
    name: Implement
    prompt: Do the thing.
    provider: "@executor"
    allowedTools: [file_read, file_write]
''';

void main() {
  late Directory tempDir;
  late List<String> output;
  late WorkflowValidateCommand command;
  late CommandRunner<void> runner;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_validate_test_');
    output = <String>[];
    final config = DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
    command = WorkflowValidateCommand(config: config, writeLine: output.add);
    runner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(command);
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  String writeFixture(String name, String content) {
    final file = File(p.join(tempDir.path, name));
    file.writeAsStringSync(content);
    return file.path;
  }

  group('WorkflowValidateCommand', () {
    test('missing path argument throws UsageException', () async {
      expect(() => runner.run(['validate']), throwsA(isA<UsageException>()));
    });

    for (final explicitHome in [true, false]) {
      test('validate reads ${explicitHome ? 'the DARTCLAW_HOME config' : 'the checkout config'}', () async {
        final home = Directory(p.join(tempDir.path, 'home', '.dartclaw'))..createSync(recursive: true);
        final project = Directory(p.join(tempDir.path, 'project', '.dartclaw'))..createSync(recursive: true);
        final used = File(p.join((explicitHome ? home : project).path, 'dartclaw.yaml'));
        for (final dir in [home, project]) {
          File(p.join(dir.path, 'dartclaw.yaml')).writeAsStringSync('port: 3333\n');
        }
        // Only the file that is read can be refused, and the refusal names it.
        used.writeAsStringSync('not_a_section: true\n');
        final command = WorkflowValidateCommand(
          environment: {'HOME': p.dirname(home.path), if (explicitHome) 'DARTCLAW_HOME': home.path},
          currentDirectory: p.dirname(project.path),
          writeLine: output.add,
        );

        await expectLater(
          (CommandRunner<void>(
            'dartclaw',
            'test',
          )..addCommand(command)).run(['validate', writeFixture('valid.yaml', _validYaml)]),
          throwsA(isA<ConfigLoadException>().having((e) => e.message, 'message', contains(used.path))),
        );
      });
    }

    test('valid workflow: exits 0 and prints OK result', () async {
      final path = writeFixture('valid.yaml', _validYaml);
      await runner.run(['validate', path]);

      final joined = output.join('\n');
      expect(exitCode, 0);
      expect(joined, contains('Result: OK'));
      expect(joined, isNot(contains('Validation errors')));
      expect(joined, isNot(contains('Warnings')));
    });

    test('valid workflow: output contains the path', () async {
      final path = writeFixture('valid.yaml', _validYaml);
      await runner.run(['validate', path]);

      final joined = output.join('\n');
      expect(joined, contains(path));
    });

    test('warnings-only workflow: exits 0 and shows warnings section', () async {
      final path = writeFixture('warnings.yaml', _warningsOnlyYaml);
      await runner.run(['validate', path]);

      final joined = output.join('\n');
      expect(exitCode, 0);
      expect(joined, contains('Warnings'));
      expect(joined, contains('Result: OK with warnings'));
      expect(joined, isNot(contains('Validation errors')));
    });

    test('validation error workflow: exits 1 and shows errors section', () async {
      final path = writeFixture('error.yaml', _validationErrorYaml);
      await runner.run(['validate', path]);

      final joined = output.join('\n');
      expect(exitCode, 1);
      expect(joined, contains('Validation errors'));
      expect(joined, contains('Result: INVALID'));
    });

    test('schema validation failure: exits 1', () async {
      final path = writeFixture('missing-desc.yaml', _missingDescriptionYaml);
      await runner.run(['validate', path]);

      expect(exitCode, 1);
      final joined = output.join('\n');
      expect(joined, contains('INVALID'));
    });

    test('continueSession is judged by what a provider can do, not by which providers the config lists', () async {
      await runner.run(['validate', writeFixture('continue-session.yaml', _continuedSessionYaml)]);

      expect(exitCode, 0, reason: output.join('\n'));
      expect(output.last, 'Result: OK');

      output.clear();
      final unsupported = _continuedSessionYaml.replaceFirst('provider: claude', 'provider: goose');
      await runner.run(['validate', writeFixture('unsupported.yaml', unsupported)]);

      expect(exitCode, 1);
      expect(output, contains(contains('targets provider "goose" which does not support session continuity')));
    });

    test('malformed YAML: exits 1 and shows parse error', () async {
      final path = writeFixture('malformed.yaml', _malformedYaml);
      await runner.run(['validate', path]);

      expect(exitCode, 1);
      final joined = output.join('\n');
      expect(joined, contains('Parse error'));
    });

    test('non-existent file: exits 1', () async {
      await runner.run(['validate', '/non/existent/path.yaml']);

      expect(exitCode, 1);
    });

    test('warnings-only parity: same file passes registry loading', () async {
      // A warnings-only fixture should both:
      //   (1) exit 0 through workflow validate
      //   (2) load through registry without exclusion
      // This test proves (1). Registry test file proves (2) with the same fixture.
      final path = writeFixture('warnings.yaml', _warningsOnlyYaml);
      await runner.run(['validate', path]);

      expect(exitCode, 0, reason: 'Warnings-only definition should exit 0');
    });

    test('error fixture parity: same file is excluded by registry', () async {
      // A hard-error fixture should both:
      //   (1) exit non-zero through workflow validate
      //   (2) be excluded from registry loading
      // This test proves (1). Registry test file proves (2) with the same fixture.
      final path = writeFixture('error.yaml', _validationErrorYaml);
      await runner.run(['validate', path]);

      expect(exitCode, 1, reason: 'Hard-error definition should exit 1');
    });

    test('--skills: unresolvable skill ref warns naming step id, skill, and provider', () async {
      final introspector = FakeSkillIntrospector({
        'claude': {'andthen:review', 'andthen:plan'},
      });
      final config = DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
      final skillCommand = WorkflowValidateCommand(config: config, writeLine: output.add, introspector: introspector);
      final skillRunner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(skillCommand);
      final path = writeFixture('skill.yaml', _skillStepYaml);

      await skillRunner.run(['validate', path, '--skills']);

      final joined = output.join('\n');
      expect(exitCode, 0, reason: 'skill warnings are advisory, never INVALID');
      expect(introspector.calls, hasLength(1));
      expect(joined, contains('Skill warnings'));
      expect(joined, contains('step=review'));
      expect(joined, contains('andthen:reveiw'));
      expect(joined, contains('provider "claude"'));
      expect(joined, contains('Result: OK with warnings'));
    });

    test('without --skills: no probe is invoked and a resolvable-skill workflow stays clean', () async {
      final introspector = FakeSkillIntrospector({
        'claude': {'andthen:review'},
      });
      final config = DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
      final skillCommand = WorkflowValidateCommand(config: config, writeLine: output.add, introspector: introspector);
      final skillRunner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(skillCommand);
      final path = writeFixture('skill.yaml', _skillStepYaml);

      await skillRunner.run(['validate', path]);

      final joined = output.join('\n');
      expect(introspector.calls, isEmpty, reason: 'probe must only run under --skills');
      expect(joined, isNot(contains('Skill warnings')));
    });

    test('--skills: a plugin at another version warns with both versions and the update commands', () async {
      final introspector = FakeSkillIntrospector(
        const {},
        pluginsByProvider: const {'claude': PluginState.installed(version: '0.31.0', enabled: true)},
      );
      final config = DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
      final skillCommand = WorkflowValidateCommand(config: config, writeLine: output.add, introspector: introspector);
      final skillRunner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(skillCommand);
      final path = writeFixture(
        'skill.yaml',
        _skillStepYaml.replaceFirst('andthen:reveiw', 'dartclaw:discover-andthen-plan'),
      );

      await skillRunner.run(['validate', path, '--skills']);

      expect(exitCode, 0, reason: 'skill warnings are advisory, never INVALID');
      expect(
        output,
        contains(
          allOf(
            contains('[step=review] skill "dartclaw:discover-andthen-plan"'),
            contains('provider "claude": Plugin dartclaw@dartclaw is 0.31.0'),
            contains('$dartclawVersion is required'),
            contains('claude plugin marketplace add DartClaw/dartclaw@v$dartclawVersion'),
          ),
        ),
      );
      expect(introspector.calls, isEmpty, reason: 'the plugin check decides the ref');
    });

    test('--skills: a dartclaw skill the plugin does not carry warns naming the step and the skill', () async {
      final introspector = FakeSkillIntrospector(
        const {},
        pluginsByProvider: const {'claude': PluginState.installed(version: dartclawVersion, enabled: true)},
      );
      final config = DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
      final skillCommand = WorkflowValidateCommand(config: config, writeLine: output.add, introspector: introspector);
      final skillRunner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(skillCommand);
      final path = writeFixture('skill.yaml', _skillStepYaml.replaceFirst('andthen:reveiw', 'dartclaw:no-such-skill'));

      await skillRunner.run(['validate', path, '--skills']);

      expect(exitCode, 0, reason: 'skill warnings are advisory, never INVALID');
      expect(
        output,
        contains(
          startsWith(
            '  [step=review] skill "dartclaw:no-such-skill" is not resolvable for provider "claude": '
            'Plugin dartclaw@dartclaw $dartclawVersion has no such skill. It has: ',
          ),
        ),
      );
      expect(output.join('\n'), contains('Result: OK with warnings (1 warning'));
    });

    test('--skills: probe failure degrades to a note, never a hard failure', () async {
      final introspector = _UnavailableSkillIntrospector();
      final config = DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
      final skillCommand = WorkflowValidateCommand(config: config, writeLine: output.add, introspector: introspector);
      final skillRunner = CommandRunner<void>('dartclaw', 'DartClaw CLI')..addCommand(skillCommand);
      final path = writeFixture('skill.yaml', _skillStepYaml);

      await skillRunner.run(['validate', path, '--skills']);

      final joined = output.join('\n');
      expect(exitCode, 0, reason: 'a failed probe must not fail validation');
      expect(joined, contains('Skill resolution not checked'));
      expect(joined, isNot(contains('Skill warnings')));
    });

    test("validate reads the checkout's .dartclaw/dartclaw.yaml as run --standalone does", () async {
      final checkout = Directory(p.join(tempDir.path, 'checkout'))..createSync();
      Directory(p.join(checkout.path, '.dartclaw')).createSync();
      // The definition is clean unless the executor role runs on Codex, which has no tool allowlist.
      String config(String provider) =>
          'data_dir: ${tempDir.path}\nworkflow:\n  defaults:\n    executor:\n      provider: $provider\n';
      writeFixture(p.join('checkout', '.dartclaw', 'dartclaw.yaml'), config('codex'));
      final explicitConfig = writeFixture('explicit.yaml', config('claude'));
      final path = writeFixture('executor.yaml', _executorRoleYaml);
      final checkoutRunner = CommandRunner<void>('dartclaw', 'test')
        ..argParser.addOption('config')
        ..addCommand(
          WorkflowValidateCommand(
            writeLine: output.add,
            environment: {'HOME': p.join(tempDir.path, 'home')},
            currentDirectory: checkout.path,
          ),
        );

      await checkoutRunner.run(['validate', path]);

      expect(output.last, 'Result: OK with warnings (1 warning)');
      expect(output, contains(allOf(contains('[step=implement]'), contains('allowedTools for Codex'))));

      output.clear();
      await checkoutRunner.run(['--config', explicitConfig, 'validate', path]);

      expect(output.last, 'Result: OK');
    });

    test('every starting point the plugin ships validates with no error', () async {
      final library = (await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_cli/src/runner.dart')))!;
      final startingPoints = Directory.fromUri(library.resolve('../../../../plugin/workflows/'))
          .listSync()
          .whereType<File>()
          .where((file) => p.extension(file.path) == '.yaml')
          .toList();
      expect(startingPoints, isNotEmpty);

      for (final file in startingPoints) {
        output.clear();
        await runner.run(['validate', file.path]);

        final reason = '${p.basename(file.path)}\n${output.join('\n')}';
        expect(exitCode, 0, reason: reason);
        expect(output.last, anyOf('Result: OK', startsWith('Result: OK with warnings')), reason: reason);
      }
    });

    test('output sections: errors appear before warnings', () async {
      // A workflow with both errors and warnings.
      const bothYaml = '''
name: both-issues
description: Workflow with both errors and warnings.
steps:
  - id: gate
    name: Gate
    type: approval
    parallel: true
  - id: work
    name: Work
    prompt: Do the thing.
  - id: approval-loop
    name: Approval Loop
    type: loop
    maxIterations: 3
    exitGate: "work.done == true"
    steps:
      - id: loop-gate
        name: Loop Gate
        type: approval
        prompt: Approve to continue.
''';
      final path = writeFixture('both.yaml', bothYaml);
      await runner.run(['validate', path]);

      final joined = output.join('\n');
      final errorsPos = joined.indexOf('Validation errors');
      final warningsPos = joined.indexOf('Warnings');
      expect(errorsPos, isNot(-1));
      expect(warningsPos, isNot(-1));
      expect(errorsPos, lessThan(warningsPos), reason: 'Errors should appear before warnings');
    });
  });
}
