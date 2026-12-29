@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_runtime/src/runtime/standalone_execution_lease.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show posixProcessIdentity;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

// This process must not open a lock file while it holds that lease: closing the
// handle would drop the lock. It opens one only for a lease a child holds or
// nobody does.

const _deadline = Duration(seconds: 60);

const _windowsRefusesRecordReads = 'A Windows file lock also refuses reads, so another process sees no record.';
const _windowsHasNoStartIdentity = 'Processes have a start identity only on Linux and macOS.';

void main() {
  late final String fixture;

  setUpAll(() async {
    final library = await Isolate.resolvePackageUri(
      Uri.parse('package:dartclaw_runtime/src/runtime/standalone_execution_lease.dart'),
    );
    if (library == null) throw StateError('Could not resolve runtime package');
    final source = p.join(
      p.dirname(p.dirname(p.dirname(p.dirname(library.toFilePath())))),
      'test',
      'runtime',
      'fixtures',
      'standalone_lease_probe.dart',
    );
    // Keep compilation out of each child process's lease handshake.
    final compiled = Directory.systemTemp.createTempSync('standalone_lease_probe_');
    addTearDown(() => compiled.deleteSync(recursive: true));
    fixture = p.join(compiled.path, 'probe.dill');
    final result = await Process.run(Platform.resolvedExecutable, ['compile', 'kernel', source, '-o', fixture]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });

  Future<Process> startChild(List<String> arguments) async {
    final child = await Process.start(Platform.resolvedExecutable, [fixture, ...arguments]);
    addTearDown(() => child.kill(ProcessSignal.sigkill));
    child.stderr.transform(utf8.decoder).listen(printOnFailure);
    return child;
  }

  Future<({int exitCode, String output})> acquireInChild(String dir) async {
    final child = await startChild([dir]);
    final output = await child.stdout.transform(utf8.decoder).join().timeout(_deadline);
    return (exitCode: await child.exitCode.timeout(_deadline), output: output);
  }

  /// Returns once the child holds the lease of [dir]. [agentPid] is the process [command] started under it.
  Future<({Process process, int? agentPid})> holdInChild(
    String dir,
    String runId, [
    List<String> command = const [],
  ]) async {
    final child = await startChild([dir, runId, ...command]);
    final ready = await child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((_) => true, orElse: () => 'the child exited without a line')
        .timeout(_deadline);
    expect(ready, startsWith('held '));
    return (process: child, agentPid: int.tryParse(ready.substring('held '.length)));
  }

  Future<void> releaseChild(Process child) async {
    child.stdin.writeln();
    await child.stdin.flush();
    expect(await child.exitCode.timeout(_deadline), 0);
  }

  test('an unusable lock path reports the filesystem failure without claiming another owner', () async {
    final dir = _tempDir();
    final lockPath = p.join(dir, 'execution.owner.lock');
    Directory(lockPath).createSync();

    await expectLater(
      StandaloneExecutionLease.acquire(dir),
      throwsA(
        isA<StandaloneExecutionLeaseException>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('Could not acquire standalone workflow execution lock'),
            contains(lockPath),
            isNot(contains('is already active for')),
          ),
        ),
      ),
    );

    Directory(lockPath).deleteSync();
    final lease = await StandaloneExecutionLease.acquire(dir);
    await lease.release();
  });

  test('the standalone execution lease refuses another process and releases for a later owner', () async {
    final dir = _tempDir();
    final owner = await StandaloneExecutionLease.acquire(dir);
    addTearDown(owner.release);
    await owner.recordRun('run-first');

    final refused = await acquireInChild(dir);
    expect(refused.exitCode, 3, reason: refused.output);
    expect(refused.output, _namesOwner(pid, 'run-first'));
    await owner.release();

    final later = await holdInChild(dir, 'run-later');
    await expectLater(
      StandaloneExecutionLease.acquire(dir),
      throwsA(
        isA<StandaloneExecutionLeaseException>().having(
          (error) => error.message,
          'message',
          allOf(
            _namesOwner(later.process.pid, 'run-later'),
            isNot(contains('process $pid ')),
            isNot(contains('run-first')),
          ),
        ),
      ),
    );
    await releaseChild(later.process);
  }, tags: ['slow']);

  test(
    'the owner probe reports the holder from another process and nothing once released',
    () async {
      final dir = _tempDir();
      final holder = await holdInChild(dir, 'run-held');

      expect(await StandaloneExecutionLease.probe(dir), _owner(holder.process.pid, 'run-held'));

      await releaseChild(holder.process);
      expect(await StandaloneExecutionLease.probe(dir), isNull);
    },
    tags: ['slow'],
    skip: Platform.isWindows ? _windowsRefusesRecordReads : null,
  );

  test('probing a held lease from its own process keeps it held', () async {
    final dir = _tempDir();
    final lease = await StandaloneExecutionLease.acquire(dir);
    addTearDown(lease.release);
    await lease.recordRun('run-own');

    expect(await StandaloneExecutionLease.probe(dir), _owner(pid, 'run-own'));

    final refused = await acquireInChild(dir);
    expect(refused.exitCode, 3, reason: refused.output);
  }, tags: ['slow']);

  test('probing a missing directory reports no owner and creates nothing', () async {
    final existing = Directory(_tempDir());
    final missing = Directory(p.join(existing.path, 'standalone'));

    expect(await StandaloneExecutionLease.probe(missing.path), isNull);
    expect(await StandaloneExecutionLease.probe(existing.path), isNull);
    expect(existing.listSync(), isEmpty);
  });

  for (final (:name, :command) in [
    (name: 'acquiring after a killed owner ends the processes it recorded', command: _heartbeat),
    (
      name: 'acquiring after a killed owner ends a recorded process that ignores SIGTERM',
      command: 'trap "" TERM; $_heartbeat',
    ),
  ]) {
    test(
      name,
      () async {
        final dir = _tempDir();
        final beats = File(p.join(_tempDir(), 'beats'));
        final killed = await holdInChild(dir, 'run-killed', ['/bin/sh', '-c', command, beats.path]);
        final agentPid = killed.agentPid!;
        final agentIdentity = await posixProcessIdentity(agentPid);
        expect(agentIdentity, isNotNull);
        addTearDown(() async {
          if (await posixProcessIdentity(agentPid) == agentIdentity) Process.killPid(agentPid, ProcessSignal.sigkill);
        });

        killed.process.kill(ProcessSignal.sigkill);
        await killed.process.exitCode.timeout(_deadline);
        await _nextBeats(beats);
        expect(await StandaloneExecutionLease.probe(dir), isNull);

        final lease = await StandaloneExecutionLease.acquire(dir).timeout(_deadline);
        addTearDown(lease.release);
        expect(await posixProcessIdentity(agentPid), isNull);

        await lease.recordRun('run-next');
        final refused = await acquireInChild(dir);
        expect(refused.exitCode, 3, reason: refused.output);
        expect(refused.output, _namesOwner(pid, 'run-next'));
      },
      tags: ['slow'],
      skip: Platform.isWindows ? _windowsHasNoStartIdentity : null,
    );
  }

  test('a recorded process whose start identity changed is not signalled', () async {
    final dir = _tempDir();
    final beats = File(p.join(_tempDir(), 'beats'));
    Future<Process> startAgent(String path) async {
      final agent = await Process.start('/bin/sh', ['-c', _heartbeat, path]);
      addTearDown(() => agent.kill(ProcessSignal.sigkill));
      return agent;
    }

    final recorded = await startAgent(p.join(_tempDir(), 'beats'));
    final reused = await startAgent(beats.path);
    var reusedExited = false;
    unawaited(reused.exitCode.then((_) => reusedExited = true));
    File(p.join(dir, 'execution.owner.lock')).writeAsStringSync(
      '${jsonEncode({
        'pid': recorded.pid,
        'runId': 'run-killed',
        'startedAt': DateTime(2026, 1, 2).toIso8601String(),
        'processes': {'${reused.pid}': 'an earlier start', '${recorded.pid}': await posixProcessIdentity(recorded.pid)},
      })}\n',
    );

    final lease = await StandaloneExecutionLease.acquire(dir).timeout(_deadline);
    addTearDown(lease.release);

    // Its end shows that acquisition read this record, so the survival below is not vacuous.
    await recorded.exitCode.timeout(_deadline);
    await _nextBeats(beats);
    expect(reusedExited, isFalse);
  }, skip: Platform.isWindows ? _windowsHasNoStartIdentity : null);

  test(
    'an unreadable record with the lock held reports an unknown owner',
    () async {
      final dir = _tempDir();
      final holder = await holdInChild(dir, 'run-held');

      for (final content in ['', '{"pid": 4', '[]\n']) {
        File(p.join(dir, 'execution.owner.lock')).writeAsStringSync(content);
        expect(await StandaloneExecutionLease.probe(dir), _owner(null, null), reason: 'record: "$content"');
      }
      await expectLater(
        StandaloneExecutionLease.acquire(dir),
        throwsA(
          isA<StandaloneExecutionLeaseException>().having((error) => error.message, 'message', _namesUnknownOwner),
        ),
      );

      await releaseChild(holder.process);
    },
    tags: ['slow'],
    skip: Platform.isWindows ? _windowsRefusesRecordReads : null,
  );
}

/// Appends a byte to the file named by its first argument until that file's directory is gone.
/// It never reads stdin, so the end of its owner does not stop it.
const _heartbeat = r'while printf . >> "$0"; do sleep 0.05; done';

/// Waits for the process writing [beats] to append twice more. One append can be
/// in flight when a signal is sent, so a single one does not show that it still runs.
Future<void> _nextBeats(File beats) async {
  int count() => beats.existsSync() ? beats.lengthSync() : 0;
  final target = count() + 2;
  final waited = Stopwatch()..start();
  while (count() < target) {
    if (waited.elapsed > _deadline) fail('The heartbeat process stopped writing ${beats.path}');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

final _namesUnknownOwner = contains('its process and run are unknown');

Matcher _namesOwner(int pid, String runId) =>
    Platform.isWindows ? _namesUnknownOwner : contains('process $pid owns run $runId.');

Matcher _owner(int? pid, String? runId) => isA<StandaloneExecutionOwner>()
    .having((owner) => owner.pid, 'pid', pid)
    .having((owner) => owner.runId, 'runId', runId);

String _tempDir() {
  final directory = Directory.systemTemp.createTempSync('dartclaw_standalone_lease_');
  addTearDown(() {
    if (directory.existsSync()) directory.deleteSync(recursive: true);
  });
  return directory.path;
}
