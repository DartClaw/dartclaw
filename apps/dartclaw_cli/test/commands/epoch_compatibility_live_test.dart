@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'installation_live_support.dart';

void main() {
  test('released epoch 1 and candidate epoch 2 refuse each other', () async {
    final binary = Platform.environment['DARTCLAW_TEST_EPOCH1_BIN'];
    if (binary == null || !p.isAbsolute(binary) || !await File(binary).exists()) {
      fail('DARTCLAW_TEST_EPOCH1_BIN must point to a staged release executable.');
    }
    final fresh = await TestPostgresInstallation.create(addTearDown);
    final old = await TestPostgresInstallation.create(addTearDown);
    final blank = await old.database('blank');
    Future<ProcessResult> previous(TestPostgresInstallation fixture, {bool fix = false, String? dsn}) async {
      final environment = installationEnvironment(fixture, dsn: dsn);
      final config = File(p.join(fixture.root.path, 'dartclaw.yaml'));
      if (!await config.exists()) {
        final port = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final ephemeral = port.port;
        await port.close();
        await secureWriteFile(
          config,
          'data_dir: ${fixture.root.path}\nport: $ephemeral\ndatabase:\n  url: \${DARTCLAW_DATABASE_URL}\n',
        );
      }
      return Process.run(
        binary,
        ['--config', config.path, 'doctor', if (fix) '--fix'],
        workingDirectory: fixture.root.path,
        environment: environment,
        includeParentEnvironment: false,
      );
    }

    final version = await Process.run(
      binary,
      ['--version'],
      environment: installationEnvironment(old),
      includeParentEnvironment: false,
    );
    expect(version.exitCode, 0);
    final release = (version.stdout as String).trim();
    expect(release, isIn(const ['0.31.0', '0.32.1']));
    print('Testing the released epoch-1 client v$release.');
    final setup = await previous(old, fix: true);
    expect(setup.stdout, contains('[pass] database.schema'));
    await previous(old);
    final released = await old.observe();
    expect((await released.query('SELECT epoch FROM dartclaw_schema')).single['epoch'], 1);
    final config = installationConfig(old);
    final sessions = SessionService(baseDir: config.sessionsDir);
    final session = await sessions.createSession();
    await MessageService(baseDir: config.sessionsDir)
        .insertMessage(sessionId: session.id, role: 'user', content: 'Synthetic protected payload.');
    await populateTask(released, 'old');
    final workspace = File(p.join(config.workspaceDir, 'MEMORY.md'));
    await workspace.writeAsString('protected history');
    final artifact = File(p.join(old.root.path, 'tasks', 'old', 'artifacts', 'proof.txt'));
    await artifact.parent.create(recursive: true);
    await artifact.writeAsString('retained');
    final empty = await old.observe(dsn: blank);
    final source = await databaseSnapshot(released);
    final files = await snapshot(old.root);
    expect(await databaseSnapshot(empty), isEmpty);
    final refusal = throwsA(
      isA<SchemaIncompatibleException>().having((e) => e.action, 'guidance', contains('restore matching')),
    );
    for (final command in ['serve', 'status', 'cleanup', 'cleanup --dry-run', 'cleanup --enforce', 'rebuild-index']) {
      final response = await offline(config, command);
      expect(response, contains('restore matching'), reason: command);
      expect(response, contains('exit=1'));
      expect(response, isNot(contains('SyntheticInstallX9')));
      expect(await databaseSnapshot(released), source);
      expect(await snapshot(old.root), files);
    }
    for (final dsn in [old.dsn, blank]) {
      for (final fix in [false, true]) {
        final response = await doctor(old, fix: fix, dsn: dsn);
        expect(response, contains('restore matching'));
        expect(await databaseSnapshot(released), source);
        expect(await databaseSnapshot(empty), isEmpty);
        expect(await snapshot(old.root), files);
      }
      var calls = 0;
      await expectLater(provisionWithInit(old, dsn: dsn, beforeProvision: () => calls++), refusal);
      expect(calls, 0);
      expect(await databaseSnapshot(released), source);
      expect(await databaseSnapshot(empty), isEmpty);
      expect(await snapshot(old.root), files);
    }
    await (await fresh.open(initialize: true)).close();
    final selected = await fresh.observe();
    await populateTask(selected, 'proof');
    await secureWriteFile(
      File(p.join(fresh.root.path, 'dartclaw.yaml')),
      'data_dir: ${fresh.root.path}\ndatabase:\n  url: \${DARTCLAW_DATABASE_URL}\n',
    );
    final catalog = await databaseSnapshot(selected);
    // The released client writes its own connection audit before schema inspection.
    // Keep that process and its scratch files in a separate disposable instance.
    final probe = await TestPostgresInstallation.create(addTearDown);
    final protected = await snapshot(fresh.root);
    final refused = await previous(probe, dsn: fresh.dsn);
    expect(refused.exitCode, 1);
    expect(refused.stdout, contains('expected epoch 1, found 2'));
    expect(await databaseSnapshot(selected), catalog);
    expect(await snapshot(fresh.root), protected);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
