import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/cleanup_command.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show SessionMaintenanceService, formatByteSize;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;
  late String sessionsDir;
  late List<String> output;
  late int? exitCode;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_cleanup_test_');
    sessionsDir = '${tempDir.path}/sessions';
    Directory(sessionsDir).createSync(recursive: true);
    output = [];
    exitCode = null;
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// Runs the cleanup command via a CommandRunner with the given [args].
  Future<void> runCleanup(
    List<String> args, {
    DartclawConfig? config,
    DatabaseBackendFactory? taskBackendFactory,
  }) async {
    final cfg = config ?? DartclawConfig(server: ServerConfig(dataDir: tempDir.path));
    final command = CleanupCommand(
      config: cfg,
      taskBackendFactory: taskBackendFactory,
      writeLine: output.add,
      exitFn: (code) => exitCode = code,
    );

    final runner = CommandRunner<void>('dartclaw', 'test')..addCommand(_TestSessionsCommand(command));

    await runner.run(['sessions', 'cleanup', ...args]);
  }

  test('cleanup protects configured cron sessions by id or name until the job is removed', () async {
    final sessions = SessionService(baseDir: sessionsDir);
    final config = DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path),
      scheduling: const SchedulingConfig(
        jobs: [
          {'id': 'weekly', 'name': 'former-weekly', 'schedule': '0 2 * * 1', 'prompt': 'weekly digest'},
          {'name': 'legacy', 'schedule': '0 2 * * 1', 'prompt': 'legacy digest'},
        ],
      ),
      sessions: SessionConfig(maintenanceConfig: const SessionMaintenanceConfig(cronRetentionHours: 168)),
    );
    final ids = <String, String>{};
    for (final job in ['weekly', 'legacy', 'removed']) {
      final session = await sessions.getOrCreateByKey(SessionKey.cronSession(jobId: job), type: SessionType.cron);
      _backdateSession(sessionsDir, session.id, const Duration(days: 9));
      ids[job] = session.id;
    }
    await runCleanup(['--dry-run'], config: config);
    expect(output.join(' '), contains('1 session (cron_retention'));
    expect(await sessions.getSession(ids['removed']!), isNotNull);
    await runCleanup(['--enforce'], config: config, taskBackendFactory: (_) async => throw StateError('offline'));
    expect(await sessions.getSession(ids['weekly']!), isNotNull);
    expect(await sessions.getSession(ids['legacy']!), isNotNull);
    expect(await sessions.getSession(ids['removed']!), isNull);
  });

  test('agrees with scheduled maintenance on retention boundaries', () async {
    final sessions = SessionService(baseDir: sessionsDir);
    final protected = await sessions.createSession(type: SessionType.main);
    final aged = await sessions.createSession();
    final countTarget = await sessions.createSession();
    final survivor = await sessions.createSession();
    final oldArchive = await sessions.createSession();
    final newArchive = await sessions.createSession();
    for (final archive in [oldArchive, newArchive]) {
      await sessions.updateSessionType(archive.id, SessionType.archive);
    }
    for (final (session, days) in [
      (protected, 90),
      (aged, 60),
      (countTarget, 7),
      (survivor, 1),
      (oldArchive, 50),
      (newArchive, 20),
    ]) {
      _backdateSession(sessionsDir, session.id, Duration(days: days));
    }
    const ageAndCount = SessionMaintenanceConfig(pruneAfterDays: 30, maxSessions: 1, cronRetentionHours: 0);
    SessionMaintenanceService scheduled(SessionMaintenanceConfig config) => SessionMaintenanceService(
      sessions: sessions,
      config: config,
      activeChannelKeys: const {},
      activeJobIds: const {},
      sessionsDir: sessionsDir,
    );
    DartclawConfig configured(SessionMaintenanceConfig config) => DartclawConfig(
      server: ServerConfig(dataDir: tempDir.path),
      sessions: SessionConfig(maintenanceConfig: config),
    );

    final preview = await scheduled(ageAndCount).run(modeOverride: MaintenanceMode.warn);
    expect(preview.actions.map((action) => (action.sessionId, action.reason, action.applied)), [
      (aged.id, 'stale', false),
      (countTarget.id, 'count_cap', false),
    ]);
    await runCleanup(['--dry-run'], config: configured(ageAndCount));
    expect(output.join(' '), contains('stale: 1'));
    expect(output.join(' '), contains('count_cap: 1'));
    expect((await sessions.getSession(aged.id))!.type, SessionType.user);
    await runCleanup(['--enforce'], config: configured(ageAndCount));
    expect((await sessions.getSession(aged.id))!.type, SessionType.archive);
    expect((await sessions.getSession(countTarget.id))!.type, SessionType.archive);
    expect((await sessions.getSession(survivor.id))!.type, SessionType.user);
    expect((await sessions.getSession(protected.id))!.type, SessionType.main);

    const disk = SessionMaintenanceConfig(pruneAfterDays: 0, maxSessions: 0, cronRetentionHours: 0, maxDiskMb: 1);
    final padding = File('$sessionsDir/${protected.id}/sized-fixture');
    final bytes = Directory(sessionsDir)
        .listSync(recursive: true)
        .whereType<File>()
        .fold(0, (total, file) => total + file.lengthSync());
    final size = (1024 * 1024 * 0.8).toInt() - bytes;
    padding.writeAsBytesSync(List<int>.filled(size, 0));
    expect((await scheduled(disk).run(modeOverride: MaintenanceMode.enforce)).actions, isEmpty);
    await runCleanup(['--enforce'], config: configured(disk));
    expect(await sessions.getSession(oldArchive.id), isNotNull);
    padding.writeAsBytesSync([0], mode: FileMode.append);
    final diskPreview = await scheduled(disk).run(modeOverride: MaintenanceMode.warn);
    expect(diskPreview.actions.single.sessionId, oldArchive.id);
    expect(diskPreview.actions.single.applied, isFalse);
    await runCleanup(['--dry-run'], config: configured(disk));
    expect(await sessions.getSession(oldArchive.id), isNotNull);
    final finalReport = await scheduled(disk).run(modeOverride: MaintenanceMode.enforce);
    expect(finalReport.actions.single.sessionId, oldArchive.id);
    expect(finalReport.actions.single.applied, isTrue);
    expect(await sessions.getSession(oldArchive.id), isNull);
    expect(await sessions.getSession(newArchive.id), isNotNull);
  });

  group('CleanupCommand', () {
    // The cleanup report and the scheduled-cleanup log line render every byte
    // figure through this one function; the server's page helper is a different
    // formatter and is deliberately not shared with it.
    test('byte figures render one tier per magnitude with one decimal above bytes', () {
      expect(formatByteSize(1023), '1023 B');
      expect(formatByteSize(1536), '1.5 KB');
      expect(formatByteSize(2 * 1024 * 1024), '2.0 MB');
      expect(formatByteSize(1610612736), '1.5 GB');
    });

    test('cleanup with empty sessions dir reports no actions', () async {
      await runCleanup([]);

      expect(output, anyElement(contains('Session Maintenance Report')));
      expect(output, anyElement(contains('No actions needed.')));
      expect(exitCode, 0);
    });

    test('cleanup with --dry-run always uses warn mode', () async {
      final config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path),
        sessions: SessionConfig(maintenanceConfig: const SessionMaintenanceConfig(mode: MaintenanceMode.enforce)),
      );

      await runCleanup(['--dry-run'], config: config);

      expect(output, anyElement(contains('warn (--dry-run override)')));
      expect(exitCode, 0);
    });

    test('cleanup with --enforce always uses enforce mode', () async {
      await runCleanup(['--enforce']);

      expect(output, anyElement(contains('enforce (--enforce override)')));
      expect(exitCode, 0);
    });

    test('cleanup with no flags respects config mode', () async {
      final config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path),
        sessions: SessionConfig(maintenanceConfig: const SessionMaintenanceConfig(mode: MaintenanceMode.enforce)),
      );

      await runCleanup([], config: config);

      expect(output, anyElement(contains('enforce (config)')));
      expect(exitCode, 0);
    });

    test('cleanup with both --dry-run and --enforce throws UsageException', () async {
      expect(() => runCleanup(['--dry-run', '--enforce']), throwsA(isA<UsageException>()));
    });

    test('output format includes summary sections', () async {
      await runCleanup([]);

      expect(output, anyElement(contains('Session Maintenance Report')));
      expect(output, anyElement(contains('Mode:')));
      expect(output, anyElement(contains('Sessions:')));
      expect(output, anyElement(contains('Disk usage:')));
    });

    test('cleanup exit code 0 on success', () async {
      await runCleanup([]);
      expect(exitCode, 0);
    });

    test('cleanup archives stale sessions in enforce mode', () async {
      // Create a stale session
      final sessions = SessionService(baseDir: sessionsDir);
      final s = await sessions.createSession();
      _backdateSession(sessionsDir, s.id, const Duration(days: 60));

      final config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path),
        sessions: SessionConfig(
          maintenanceConfig: const SessionMaintenanceConfig(mode: MaintenanceMode.enforce, pruneAfterDays: 30),
        ),
      );

      await runCleanup([], config: config);

      expect(output, anyElement(contains('Archived:')));
      expect(output, anyElement(contains('stale')));
      expect(exitCode, 0);
    });

    test('cleanup with --dry-run does not modify sessions', () async {
      final sessions = SessionService(baseDir: sessionsDir);
      final s = await sessions.createSession();
      _backdateSession(sessionsDir, s.id, const Duration(days: 60));

      final config = DartclawConfig(
        server: ServerConfig(dataDir: tempDir.path),
        sessions: SessionConfig(
          maintenanceConfig: const SessionMaintenanceConfig(mode: MaintenanceMode.enforce, pruneAfterDays: 30),
        ),
      );

      await runCleanup(['--dry-run'], config: config);

      // Session should still be user type (not archived)
      final fetched = await sessions.getSession(s.id);
      expect(fetched!.type, SessionType.user);
    });
  });
}

class _TestSessionsCommand extends Command<void> {
  new(CleanupCommand cleanup) {
    addSubcommand(cleanup);
  }

  @override
  String get name => 'sessions';

  @override
  String get description => 'test sessions';
}

void _backdateSession(String sessionsDir, String sessionId, Duration age) {
  final metaFile = File('$sessionsDir/$sessionId/meta.json');
  final backdated = DateTime.now().subtract(age).toIso8601String();
  final updated = metaFile.readAsStringSync().replaceAllMapped(
    RegExp(r'"updatedAt":"[^"]*"'),
    (_) => '"updatedAt":"$backdated"',
  );
  metaFile.writeAsStringSync(updated);
}
