import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class ShellEvidenceRecipe._(final DartclawConfig config, final String _python, final File _script) {
  static Future<ShellEvidenceRecipe> load(Directory temp) async {
    final library = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
    final guide = await File.fromUri(library!.resolve('../../../docs/guide/recipes/04-knowledge-inbox.md'))
        .readAsString();
    const heading = '### Worked example: commit history as evidence';
    final offset = guide.indexOf(heading);
    expect(offset, isNonNegative, reason: 'the inbox recipe is missing its worked shell example');
    final example = guide.substring(offset);
    String fence(String language) {
      final match = RegExp('```$language\\r?\\n([\\s\\S]*?)```').firstMatch(example);
      expect(match, isNotNull, reason: 'the worked example has no $language fence');
      return match!.group(1)!;
    }

    final script = File(p.join(temp.path, 'commit-evidence.py'));
    await script.writeAsString(fence('python'));
    final yaml = fence('yaml');
    final config = DartclawConfig.load(
      configPath: p.join(temp.path, 'dartclaw.yaml'),
      fileReader: (_) => yaml,
      env: const {},
      resolveStoredCredentials: false,
    );
    final python = await Process.run('python3', ['-c', 'import sys; print(sys.executable)']);
    expect(python.exitCode, 0, reason: 'python3 is required: ${python.stderr}');
    final executable = (python.stdout as String).trim();
    expect(p.isAbsolute(executable), isTrue, reason: 'python3 must resolve to an absolute executable');
    return ShellEvidenceRecipe._(config, executable, script);
  }

  ScheduledJob compose(Directory repository, String dataDir, {String? urlBase}) {
    final entry = config.scheduling.jobs.single;
    final command = (entry['command'] as List).cast<String>();
    return composeConfigJobs(
      SchedulingConfig(
        jobs: [
          {
            ...entry,
            'command': [_python, _script.path, repository.path, urlBase ?? command[3], ...command.skip(4)],
          },
        ],
      ),
      outstandingDefinitions: const {},
      taskService: TaskService(InMemoryTaskRepository()),
      credentials: const CredentialsConfig(),
      dataDir: dataDir,
    ).jobs.single;
  }
}

Future<Directory> createEvidenceRepo(Directory parent) async {
  final repository = await Directory(p.join(parent.path, 'dartclaw')).create();
  await _git(repository, ['init', '-b', 'main']);
  return repository;
}

Future<String> commitEvidence(Directory repository, String message, {required String at}) async {
  await _git(
    repository,
    [
      '-c',
      'user.name=Kim Example',
      '-c',
      'user.email=kim@example.test',
      'commit',
      '--allow-empty',
      '--allow-empty-message',
      '--cleanup=verbatim',
      '--no-gpg-sign',
      '-m',
      message,
    ],
    environment: {'GIT_AUTHOR_DATE': at, 'GIT_COMMITTER_DATE': at},
  );
  return _git(repository, ['rev-parse', 'HEAD']);
}

Future<String> _git(Directory repository, List<String> args, {Map<String, String>? environment}) async {
  final result = await Process.run('git', args, workingDirectory: repository.path, environment: environment);
  expect(result.exitCode, 0, reason: 'git ${args.join(' ')} failed: ${result.stderr}');
  return (result.stdout as String).trim();
}
