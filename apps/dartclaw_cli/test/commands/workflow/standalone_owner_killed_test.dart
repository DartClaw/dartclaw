@Tags(['slow'])
@TestOn('mac-os || linux')
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_workflow/dartclaw_workflow.dart' show posixProcessIdentity, terminateProcessIdentities;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Bounds a missing signal; a healthy run settles each wait within seconds.
const _deadline = Duration(seconds: 60);

const _definition = '''
name: two-items
description: One agent step, then one agent step per item
steps:
  - id: first
    name: First
    type: agent
    prompt: work on first
    outputs:
      items:
        format: json
        schema:
          type: array
          items:
            type: string
  - id: each
    name: Each
    type: foreach
    map_over: items
    max_parallel: 1
    steps:
      - id: item
        name: Item
        type: agent
        prompt: "work on {{map.item}}"
''';

void main() {
  late String packageConfig;
  late String fixture;
  late Directory dataDir;
  late File journal;
  final children = <Process>[];
  final agents = <int, String>{};

  setUpAll(() async {
    final library = await Isolate.resolvePackageUri(
      Uri.parse('package:dartclaw_cli/src/commands/workflow/workflow_run_command.dart'),
    );
    if (library == null) throw StateError('Could not resolve dartclaw_cli package root');
    final packageRoot = p.normalize(p.join(library.toFilePath(), '..', '..', '..', '..', '..'));
    packageConfig = p.join(p.dirname(p.dirname(packageRoot)), '.dart_tool', 'package_config.json');
    final compiled = Directory.systemTemp.createTempSync('dartclaw_standalone_owner_fixture_');
    addTearDown(() => compiled.deleteSync(recursive: true));
    fixture = p.join(compiled.path, 'owner.dill');
    // Compiled once, so no child's start-up eats into the deadline of the event it is awaited for.
    final compile = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      '--packages=$packageConfig',
      p.join(packageRoot, 'test', 'commands', 'workflow', 'fixtures', 'standalone_owner_process.dart'),
      '-o',
      fixture,
    ]);
    expect(compile.exitCode, 0, reason: '${compile.stdout}\n${compile.stderr}');
  });

  setUp(() {
    dataDir = Directory.systemTemp.createTempSync('dartclaw_standalone_owner_killed_');
    journal = File(p.join(dataDir.path, 'agents.journal'));
    final definitions = Directory(p.join(dataDir.path, 'workflows', 'custom'))..createSync(recursive: true);
    File(p.join(definitions.path, 'two-items.yaml')).writeAsStringSync(_definition);
  });

  tearDown(() async {
    for (final child in children) {
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;
    }
    children.clear();
    await terminateProcessIdentities(agents);
    agents.clear();
    dataDir.deleteSync(recursive: true);
  });

  Future<_Child> start(List<String> command) async {
    final process = await Process.start(Platform.resolvedExecutable, [
      '--packages=$packageConfig',
      fixture,
      dataDir.path,
      journal.path,
      ...command,
      '--standalone',
      '--json',
    ], workingDirectory: dataDir.path);
    children.add(process);
    return _Child(process);
  }

  Future<Map<String, dynamic>> status(String runId) async {
    final child = await start(['status', runId]);
    expect(await child.exitCode, 0, reason: child.output);
    return jsonDecode(child.stdout.join('\n')) as Map<String, dynamic>;
  }

  /// The last beat of the agent [pid], or null before its first.
  int? lastBeat(int pid) =>
      _journalLines(journal)
          .map((line) => line.split(' '))
          .where((fields) => fields.first == '$pid')
          .map((fields) => int.parse(fields[1]))
          .lastOrNull;

  test('a killed owner is resumed with one command and its agent stops writing first', () async {
    final owner = await start(['run', 'two-items']);
    final orphan = await _until('the agent of the second item', owner, () {
      final started = _journalLines(journal).where((line) => line.startsWith('start run beta ')).firstOrNull;
      return started == null ? null : int.parse(started.split(' ').last);
    });
    agents[orphan] = (await posixProcessIdentity(orphan))!;
    await _until('its first beat', owner, () => lastBeat(orphan));
    final runId =
        owner.stdout
                .map((line) => jsonDecode(line) as Map<String, dynamic>)
                .firstWhere((event) => event['type'] == 'run_started')['run']['id']
            as String;

    owner.process.kill(ProcessSignal.sigkill);
    expect(await owner.exitCode, -ProcessSignal.sigkill.signalNumber);
    final beatAtDeath = lastBeat(orphan)!;

    final orphaned = await status(runId);
    expect(orphaned['status'], 'running');
    expect(orphaned['owner'], {'active': false});
    final cutOff = _taskIds(orphaned, {'running'});
    expect(cutOff, hasLength(1), reason: 'the owner died inside the second item');
    // Taking the raw lock shows the lease is free without the takeover that would end the orphan.
    final lock = await File(p.join(dataDir.path, 'standalone', 'execution.owner.lock')).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
    } finally {
      await lock.close();
    }
    await _until('the orphan to keep writing', null, () => lastBeat(orphan)! > beatAtDeath + 1 ? true : null);

    final resume = await start(['resume', runId]);
    expect(await resume.exitCode, 0, reason: resume.output);

    final finished = await status(runId);
    expect(finished['status'], 'completed');
    final lines = _journalLines(journal);
    final starts = [
      for (final line in lines)
        if (line.startsWith('start ')) line.split(' ').sublist(1, 3).join(' '),
    ];
    expect(starts, ['run first', 'run alpha', 'run beta', 'resume beta']);
    final resumedStart = lines.indexWhere((line) => line.startsWith('start resume beta '));
    expect(
      lines.skip(resumedStart).where((line) => line.startsWith('$orphan ')),
      isEmpty,
      reason: 'the dead owner\'s agent wrote after the resumed item started',
    );
    expect(_taskIds(finished, {'queued', 'running'}), isEmpty);
    expect(_taskIds(finished, {'interrupted'}), cutOff);
  });
}

/// The journal's complete lines, so a line being appended is never read in part.
List<String> _journalLines(File journal) {
  if (!journal.existsSync()) return const [];
  final content = journal.readAsStringSync();
  return const LineSplitter().convert(content.substring(0, content.lastIndexOf('\n') + 1));
}

Set<String> _taskIds(Map<String, dynamic> status, Set<String> statuses) => {
  for (final task in (status['steps'] as List).cast<Map<String, dynamic>>())
    if (statuses.contains(task['status'])) task['id'] as String,
};

/// Polls [read] until it answers, failing at once if [writer] ends first.
Future<T> _until<T extends Object>(String what, _Child? writer, T? Function() read) async {
  final elapsed = Stopwatch()..start();
  while (true) {
    if (read() case final value?) return value;
    if (writer != null && writer.exited) fail('The owner ended before $what: ${writer.output}');
    if (elapsed.elapsed > _deadline) fail('Timed out waiting for $what: ${writer?.output ?? ''}');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A running fixture process with its output collected.
class _Child {
  new(this.process) {
    final streams = [
      for (final (stream, lines) in [(process.stdout, stdout), (process.stderr, stderr)])
        stream.transform(utf8.decoder).transform(const LineSplitter()).forEach(lines.add),
    ];
    exitCode = (() async {
      final code = await process.exitCode;
      exited = true;
      await Future.wait(streams);
      return code;
    })().timeout(_deadline * 2);
  }

  final Process process;
  final stdout = <String>[];
  final stderr = <String>[];
  late final Future<int> exitCode;
  bool exited = false;

  String get output => [...stdout, ...stderr].join('\n');
}
