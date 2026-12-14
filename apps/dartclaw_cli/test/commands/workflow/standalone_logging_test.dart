import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_cli/src/commands/config_loader.dart';
import 'package:dartclaw_cli/src/commands/workflow/live_status_line.dart';
import 'package:dartclaw_cli/src/commands/workflow/standalone_lifecycle_support.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../helpers/capturing_stdout.dart';

DartclawConfig _configFrom(String yaml) {
  final dir = Directory.systemTemp.createTempSync('standalone_config');
  addTearDown(() => dir.deleteSync(recursive: true));
  return loadCliConfig(
    configPath: p.join(dir.path, 'config.yaml'),
    env: {'HOME': dir.path},
    fileReader: (_) => 'data_dir: .\n$yaml',
  );
}

/// Installs standalone logging with real stderr swapped for a capture, emits
/// [emit], and returns what reached the terminal sink.
Future<List<String>> _captureStandaloneStderr(
  DartclawConfig config,
  void Function() emit, {
  LiveStatusLine? liveStatusLine,
  bool hasTerminal = false,
}) async {
  final stderrLines = <String>[];
  await IOOverrides.runZoned(() async {
    final logService = installStandaloneLogging(config, liveStatusLine: liveStatusLine);
    emit();
    await logService.dispose();
  }, stderr: () => CapturingStdout(stderrLines, hasTerminal: hasTerminal));
  return stderrLines;
}

void main() {
  group('standalone', () {
    late final String packageConfig;
    late final String compiledProbe;

    setUpAll(() async {
      final library = await Isolate.resolvePackageUri(
        Uri.parse('package:dartclaw_cli/src/commands/config_loader.dart'),
      );
      if (library == null) {
        throw StateError('Could not resolve dartclaw_cli package root');
      }
      final packageRoot = File.fromUri(library).parent.parent.parent.parent.path;
      final fixture = p.join(
        packageRoot,
        'test',
        'commands',
        'workflow',
        'fixtures',
        'standalone_codex_logging_probe.dart',
      );
      packageConfig = p.join(Directory(packageRoot).parent.parent.path, '.dart_tool', 'package_config.json');
      final directory = Directory.systemTemp.createTempSync('standalone_codex_logging_probe');
      addTearDown(() => directory.deleteSync(recursive: true));
      compiledProbe = p.join(directory.path, 'logging_probe.dill');

      // Compiling in each case can exhaust its timeout under parallel test load.
      final compile = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        '--packages=$packageConfig',
        fixture,
        '-o',
        compiledProbe,
      ]);
      expect(compile.exitCode, 0, reason: '${compile.stderr}');
    });

    for (final format in ['human', 'json']) {
      test('$format question warning goes only to the file with redaction', () async {
        final directory = Directory.systemTemp.createTempSync('standalone_codex_logging');
        addTearDown(() => directory.deleteSync(recursive: true));
        final logFile = '${directory.path}/dartclaw.log';
        final result = await Process.run(Platform.resolvedExecutable, [
          '--packages=$packageConfig',
          compiledProbe,
          logFile,
          format,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(result.stderr, isEmpty);
        final content = File(logFile).readAsStringSync();
        expect('Unsupported Codex user input'.allMatches(content), hasLength(1));
        expect(content, contains('Blue'));
        expect(content, isNot(contains('sk_test_ABCSECRET')));
        expect(content, isNot(contains('CUSTOM_SENTINEL')));
        expect(content.split('\n').where((line) => line.trim().isNotEmpty), hasLength(1));
      });
    }
  });

  test('an explicit WARNING level writes warnings but drops INFO from the log file', () async {
    final config = _configFrom('logging:\n  level: WARNING\n');
    final terminal = await _captureStandaloneStderr(config, () {
      Logger('ProjectService').info('Loaded 3 projects');
      Logger('WorkflowRegistry').warning('Workflow loaded with warnings');
    });

    expect(terminal, isEmpty);
    final file = File(p.join(config.logsDir, 'workflow.log')).readAsStringSync();
    expect(file, contains('Workflow loaded with warnings'));
    expect(file, isNot(contains('Loaded 3 projects')));
  });

  group('terminal level', () {
    test('the default log keeps INFO and warnings, and only errors reach stderr', () async {
      final config = _configFrom('');
      final log = File(p.join(config.logsDir, 'workflow.log'));

      final terminal = await _captureStandaloneStderr(config, () {
        Logger('ProjectService').info('Loaded 3 projects');
        Logger('WorkflowRegistry').warning('Workflow loaded with warnings');
        Logger('WorkflowExecutor').severe('Workflow execution failed');
      });

      expect(terminal.single, contains('Workflow execution failed'));
      final file = log.readAsStringSync();
      expect(file, contains('Loaded 3 projects'));
      expect(file, contains('Workflow loaded with warnings'));
      expect(file, contains('Workflow execution failed'));
    });

    test('FINE diagnostics append to the log while only errors reach the terminal', () async {
      final config = _configFrom('logging:\n  level: FINE\n');
      final log = File(p.join(config.logsDir, 'workflow.log'));
      final first = await _captureStandaloneStderr(config, () => Logger('ProjectService').fine('first run'));
      final next = await _captureStandaloneStderr(config, () {
        Logger('ProjectService').info('second run');
        Logger('ProjectService').warning('second warning');
        Logger('ProjectService').severe('second error');
      }, hasTerminal: true);

      expect(first, isEmpty);
      expect(next.single, contains('second error'));
      expect(next.single, contains('\x1b['));
      final content = log.readAsStringSync();
      expect(content, isNot(contains('\x1b[')));
      expect(content, matches(RegExp(r'first run.*second run.*second warning.*second error', dotAll: true)));
    });
  });

  group('live status line', () {
    test('an active spinner receives errors as permanent lines and omits warnings', () async {
      final written = <String>[];
      final live = LiveStatusLine(write: written.add, enabled: true, color: false, columns: () => 200);
      addTearDown(live.stop);
      live.addStep('step-4', '[step 4/17] implement[S01] (claude)');

      final terminal = await _captureStandaloneStderr(_configFrom('logging:\n  format: human\n'), () {
        Logger('WorkflowRegistry').warning('Workflow loaded with warnings');
        Logger('WorkflowExecutor').severe('Workflow execution failed');
      }, liveStatusLine: live);

      expect(terminal, isEmpty, reason: 'a record written beside the spinner lands on its half-drawn line');
      expect(written.join(), isNot(contains('Workflow loaded with warnings')));
      final recordIndex = written.indexWhere((chunk) => chunk.contains('Workflow execution failed'));
      expect(recordIndex, greaterThan(0));
      expect(written[recordIndex - 1], '\r\x1b[2K', reason: 'the spinner line is erased before the record');
      expect(written[recordIndex], endsWith('Workflow execution failed\n'));
      expect(
        written[recordIndex + 1],
        contains('[step 4/17] implement[S01] (claude)'),
        reason: 'spinner redrawn below',
      );
    });

    test('a disabled line (--json or no TTY) sends errors to stderr', () async {
      final written = <String>[];
      final live = LiveStatusLine(write: written.add, enabled: false);

      final terminal = await _captureStandaloneStderr(
        _configFrom('logging:\n  format: human\n'),
        () => Logger('WorkflowExecutor').severe('Workflow execution failed'),
        liveStatusLine: live,
      );

      expect(written, isEmpty);
      expect(terminal.single, contains('Workflow execution failed'));
    });
  });
}
