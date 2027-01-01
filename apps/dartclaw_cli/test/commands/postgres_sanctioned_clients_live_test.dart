@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_cli/src/commands/config_loader.dart';
import 'package:dartclaw_cli/src/commands/workflow/workflow_status_command.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show FileWorkflowRunRepository, WorkflowRun;
import 'package:dartclaw_workflow/testing.dart' show FakeProviderAuthPreflight;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'installation_live_support.dart';
import 'installed_server_fixture.dart';

void main() {
  test('installed cleanup shares the serving installation', () async {
    await InstalledServer.compile();
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await InstalledServer.create(fixture);
    final yaml = File(p.join(fixture.root.path, 'dartclaw.yaml'));
    await yaml.writeAsString('''
sessions:
  maintenance:
    mode: enforce
    max_disk_mb: 1
    cron_retention_hours: 1
''', mode: FileMode.append);
    await app.start();
    final live = await app.createSession();
    final attachment = await app.turn(live, 'keep this attachment', 'synthetic artifact');
    final artifact = File(p.join(fixture.root.path, 'attachments', attachment['id'] as String));
    await app.close();
    final owner = await fixture.open();
    final originals = PostgresConversations(owner, language: 'english');
    final sessions = SessionService(baseDir: app.sessions.path, conversations: originals);
    final archived = await sessions.createSession(type: SessionType.archive);
    await app.sessions.create(recursive: true);
    final legacy = await SessionService(baseDir: app.sessions.path)
        .createSessionWithIdentity(id: archived.id, type: SessionType.archive);
    final file = File(p.join(app.sessions.path, legacy.id, 'draft.data'));
    await file.writeAsBytes(List.filled(1024 * 1024 + 10, 1));
    final key = SessionKey.cronSession(jobId: 'pending');
    final fires = ScheduleFires(owner);
    final outstanding = (await fires.enqueue(
      jobId: 'pending',
      definition: 'synthetic',
      destination: 'receiver',
      sessionKey: key,
      once: false,
    ))!;
    await fires.claim(outstanding, 'execution');
    await fires.interrupt(outstanding);
    final aged = <String>[];
    for (final job in ['expired', 'pending', 'scheduled-elsewhere']) {
      final task = await sessions.getOrCreateByKey(SessionKey.cronSession(jobId: job), type: SessionType.cron);
      final stored = task.copyWith(updatedAt: DateTime.utc(2001));
      await owner.execute('UPDATE sessions SET metadata=? WHERE id=?', [jsonEncode(stored.toJson()), task.id]);
      aged.add(task.id);
    }
    await owner.close();
    final legacyDisk = await snapshot(app.sessions);
    final observer = await fixture.observe();
    final before = await databaseSnapshot(observer);
    final report = await app.command(['sessions', 'cleanup', '--dry-run']);
    expect(report.exitCode, 0, reason: '${report.stdout} ${report.stderr}');
    expect(report.stdout, contains('Deleted:        2 sessions (cron_retention: 2)'));
    expect(await databaseSnapshot(observer), before);
    await app.start();
    final owned = await databaseSnapshot(observer);
    final blocked = await app.command(['sessions', 'cleanup', '--enforce']);
    expect(blocked.exitCode, 1);
    expect(blocked.stderr, contains('serving instance owns'));
    expect(await databaseSnapshot(observer), owned);
    await app.close();
    final result = await app.command(['sessions', 'cleanup', '--enforce']);
    expect(result.exitCode, 0, reason: '${result.stdout} ${result.stderr}');
    Future<void> checkSurvivors() async {
      final remaining = (await observer.query('SELECT id FROM sessions')).map((row) => row['id']);
      expect(remaining, containsAll([archived.id, aged[1], live]));
      expect(remaining, isNot(contains(aged.first)));
      expect(remaining, isNot(contains(aged.last)));
      expect(await artifact.readAsString(), 'synthetic artifact');
      expect(
        await observer.query('SELECT * FROM attachment_uses WHERE attachment_id=?', [attachment['id']]),
        hasLength(1),
      );
    }

    await checkSurvivors();
    final scheduledOwner = await fixture.open();
    final scheduledSessions = SessionService(
      baseDir: app.sessions.path,
      conversations: PostgresConversations(scheduledOwner, language: 'english'),
    );
    final overdue = await scheduledSessions.getOrCreateByKey(
      SessionKey.cronSession(jobId: 'expired'),
      type: SessionType.cron,
    );
    await scheduledOwner.execute('UPDATE sessions SET metadata=? WHERE id=?', [
      jsonEncode(overdue.copyWith(updatedAt: DateTime.utc(2001)).toJson()),
      overdue.id,
    ]);
    await scheduledOwner.close();
    final config = loadCliConfig(configPath: yaml.path, env: app.environment());
    final runtime = await buildInstalledOwner(await fixture.open(), config);
    try {
      final job = runtime.scheduleService!.jobsForTesting.singleWhere((job) => job.id == 'session-maintenance');
      expect(await job.onExecute!(), contains('deleted=1'));
    } finally {
      await runtime.shutdown();
    }
    aged[0] = overdue.id;
    await checkSurvivors();
    expect(await snapshot(app.sessions), legacyDisk);
    expect(await observer.query("SELECT * FROM schedule_fires WHERE state='uncertain'"), hasLength(1));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('corrects and withdraws Slack evidence offline', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final config = installationConfig(fixture);
    final owner = await const InstallationOpener().call(config, initialize: true);
    final store = EvidenceStore(owner);
    final eng = DomainLabels.parse(['eng'], field: 'domains');
    final ops = DomainLabels.parse(['ops'], field: 'domains');
    const source = 'slack:C0ENG';
    const key = 'slack_history_cursor:C0ENG';
    final input = [
      for (final id in ['before', 'delete'])
        EvidenceRecordInput(
          externalId: id,
          body: 'Original $id',
          author: 'Bob',
          url: 'https://example.test/$id',
          createdAt: DateTime.utc(2026, 1),
          domains: eng,
        ),
    ];
    await store.applyDrop(source: source, mode: EvidenceDropMode.append, records: input);
    await KvService.postgres(owner).set(key, '1732190402.000300');
    const first = EvidenceLocator(source, 'before');
    const second = EvidenceLocator(source, 'delete');
    final hash = await store.currentDigest(first);
    final remove = await store.currentDigest(second);
    final edit = 'evidence $first --expect $hash --replace Corrected';
    expect(await offline(config, 'evidence $first'), contains(hash));
    expect(await offline(config, edit), contains('serving instance owns'));
    expect(await offline(config, 'evidence $second --expect $remove --withdraw'), contains('serving instance owns'));
    expect((await store.recordByLocator(first.toString()))!.body, 'Original before');
    await owner.close();
    expect(await offline(config, 'evidence $first'), contains(hash));
    expect(await offline(config, edit), contains('Corrected'));
    expect(await offline(config, edit), contains('missing or changed'));
    expect(await offline(config, 'evidence $second --expect $hash --withdraw'), contains('missing or changed'));
    expect(await offline(config, 'evidence $second --expect $remove --withdraw'), contains('Withdrawn'));
    final reopened = await fixture.open();
    final live = EvidenceStore(reopened);
    await live.applyDrop(source: source, mode: EvidenceDropMode.snapshot, records: input);
    await live.applyDrop(source: source, mode: EvidenceDropMode.append, records: input);
    expect((await live.recordByLocator(first.toString(), anyLabelOf: eng))!.body, 'Corrected');
    expect(await live.recordByLocator(first.toString(), anyLabelOf: ops), isNull);
    expect(await live.recordByLocator(second.toString()), isNull);
    expect(await reopened.query('SELECT body FROM evidence_records WHERE tombstoned_at IS NOT NULL'), [
      {'body': 'Original delete'},
    ]);
    expect(await reopened.query('SELECT locator,author FROM evidence_chunks'), [
      {'locator': first.toString(), 'author': 'Bob'},
    ]);
    expect(await KvService.postgres(reopened).get(key), '1732190402.000300');
  });

  test('epoch 2 command openers refuse before mutation and share ownership', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final root = fixture.root;
    final config = installationConfig(fixture);
    final owner = await const InstallationOpener().call(config, initialize: true);
    addTearDown(owner.close);
    final workspace = Directory(config.workspaceDir);
    final expired = Directory(config.sessionsDir)..createSync();
    final session = await SessionService(baseDir: expired.path).createSession();
    final old = Directory(p.join(expired.path, session.id));
    final metadata = File(p.join(old.path, 'meta.json'));
    await metadata.writeAsString(
      (await metadata.readAsString()).replaceAll(RegExp(r'"updatedAt":"[^"]*"'), '"updatedAt":"2000-01-01T00:00:00Z"'),
    );
    final marker = PostgresInstallation(root).marker;
    final sessions = SessionService(
      baseDir: expired.path,
      conversations: PostgresConversations(owner, language: config.database.ftsLanguage),
    );
    await sessions.createSession();
    await sessions.createSession();
    final image = await snapshot(root);
    final mode = await const InstallationOpener().inspect(config, (tx) => tx.query('SHOW transaction_read_only'));
    expect(mode.single['transaction_read_only'], 'on');
    final inspect = await offline(config, 'status');
    expect(inspect, contains('Sessions:  2'));
    expect(await snapshot(root), image);
    for (final command in ['cleanup', 'cleanup --dry-run']) {
      expect(await offline(config, command), contains('Session Maintenance Report'));
      expect(await snapshot(root), image);
    }
    for (final command in ['cleanup --enforce', 'rebuild-index']) {
      expect(await offline(config, command), contains('Another DartClaw'));
      expect(await snapshot(root), image);
    }
    expect(await workspace.exists(), isFalse);
    await owner.close();
    final identity = await marker.readAsString();
    await secureWriteFile(marker, 'invalid');
    final damaged = await snapshot(root);
    final observer = await fixture.observe();
    final original = await observer.query('SELECT * FROM sessions ORDER BY id');
    for (final command in ['serve', 'status', 'cleanup', 'cleanup --dry-run', 'cleanup --enforce', 'rebuild-index']) {
      expect(await offline(config, command), contains('restore matching'), reason: command);
      expect(await snapshot(root), damaged);
      expect(await observer.query('SELECT * FROM sessions ORDER BY id'), original);
    }
    await secureWriteFile(marker, identity);
    await seedCanonicalMemory(
      config.workspaceDir,
      topics: const {
        'proof': ['Independent maintenance proof.'],
      },
    );
    expect(await offline(config, 'rebuild-index'), contains('Rebuilt index: 1 entries'));
    expect(
      await observer.query("SELECT text FROM memory_chunks WHERE text LIKE '%Independent maintenance proof%'"),
      hasLength(1),
    );
    final history = PostgresConversations(observer, language: 'simple');
    await history.create(Session.fromJson({...session.toJson(), 'updatedAt': '2000-01-01T00:00:00Z'}), const {});
    expect(await offline(config, 'cleanup --enforce'), contains('Session Maintenance Report'));
    expect(
      (await SessionService(baseDir: expired.path, conversations: history).getSession(session.id))?.type,
      SessionType.archive,
    );
    expect((await SessionService(baseDir: expired.path).getSession(session.id))?.type, SessionType.user);
    expect(await observer.query('SELECT * FROM sessions WHERE id <> ? ORDER BY id', [session.id]), original);
    await (await fixture.open()).close();
  });

  test('manual init saves only the URL reference until explicit database setup', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.observe();
    final config = File(p.join(fixture.root.path, 'dartclaw.yaml'));
    final output = <String>[];
    await provisionWithInit(fixture, manual: true, output: output);
    expect(output.last, allOf(contains('doctor --fix'), contains('--config ${config.path} init')));
    expect(await config.readAsString(), contains(r'${DARTCLAW_DATABASE_URL}'));
    expect(await config.readAsString(), isNot(contains(fixture.dsn)));
    expect(await fixture.root.list().toList(), hasLength(1));
    expect(await db.query('SELECT 1 FROM pg_class WHERE relnamespace=current_schema()::regnamespace'), isEmpty);
    await expectLater(provisionWithInit(fixture, manual: true, skipLaunch: false), throwsA(isA<UsageException>()));
    expect(await fixture.root.list().toList(), hasLength(1));
    expect(await doctor(fixture, fix: true), contains('[pass] database.schema'));
    final marker = PostgresInstallation(fixture.root).marker;
    final identity = await marker.readAsString();
    expect(identity, isNotEmpty);
    final onboarding = File(p.join(fixture.root.path, 'workspace', 'ONBOARDING.md'));
    expect(await onboarding.exists(), isFalse);
    await provisionWithInit(fixture, manual: true, configPath: config.path);
    expect(await onboarding.exists(), isTrue, reason: 'the printed rerun finishes the setup');
    final other = await TestPostgresInstallation.create(addTearDown);
    await expectLater(provisionWithInit(other, manual: true, dsn: fixture.dsn), throwsA(isA<StorageException>()));
    expect(await other.root.list().toList(), isEmpty);
    expect(await marker.readAsString(), identity);
  });

  test('manual init refuses a config filename that database setup would reject', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final outside = await Directory.systemTemp.createTemp('init_config_');
    addTearDown(() => outside.delete(recursive: true));
    final link = await Link(p.join(outside.path, 'alias')).create(fixture.root.path);
    for (final path in [
      p.join(fixture.root.path, 'team.yaml'),
      p.join(fixture.root.path, 'conf', 'dartclaw.yaml'),
      p.join(link.path, 'team.yaml'),
    ]) {
      await expectLater(
        provisionWithInit(fixture, manual: true, configPath: path),
        throwsA(isA<UsageException>().having((e) => e.message, 'message', contains('dartclaw.yaml'))),
        reason: path,
      );
      expect(await fixture.root.list().toList(), isEmpty, reason: path);
    }
    final config = p.join(outside.path, 'team.yaml');
    await provisionWithInit(fixture, manual: true, configPath: config);
    expect(await File(config).exists(), isTrue);
  });

  test('manual init checks only a database reference that resolves', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final config = File(p.join(fixture.root.path, 'dartclaw.yaml'));
    for (var i = 0; i < 2; i++) {
      await provisionWithInit(fixture, manual: true, exportUrl: false);
      expect(await config.readAsString(), contains(r'${DARTCLAW_DATABASE_URL}'));
      expect(await fixture.root.list().toList(), hasLength(1));
    }
    final populated = await TestPostgresInstallation.create(addTearDown);
    await (await populated.open(initialize: true)).close();
    for (final database in [
      'database:\n  url: \${DARTCLAW_DATABASE_URL}\n',
      'database:\n  credential: external\ncredentials:\n  external:\n    api_key: \${DARTCLAW_DATABASE_URL}\n',
    ]) {
      await secureWriteFile(config, 'data_dir: ${fixture.root.path}\n$database');
      final saved = await snapshot(fixture.root);
      await expectLater(
        provisionWithInit(fixture, manual: true, dsn: populated.dsn),
        throwsA(isA<StorageException>()),
        reason: database,
      );
      expect(await snapshot(fixture.root), saved, reason: database);
      await provisionWithInit(fixture, manual: true, exportUrl: false);
      expect(await config.readAsString(), contains(r'${DARTCLAW_DATABASE_URL}'), reason: database);
    }
  });

  test('explicit setup opens a fresh epoch 2 pair and preserves it on reopen', () async {
    for (final provision in [true, false]) {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final instance = fixture.root;
      final config = File(p.join(instance.path, 'dartclaw.yaml'));
      if (provision) {
        await provisionWithInit(fixture);
        final generated = await config.readAsString();
        expect(generated, contains('dartclaw-postgres'));
        expect(generated, isNot(contains('SyntheticInstallX9')));
      } else {
        await secureWriteFile(config, 'data_dir: ${instance.path}\ndatabase:\n  url: \${DARTCLAW_DATABASE_URL}\n');
        expect(await doctor(fixture), contains('restore matching'));
        expect(await instance.list().toList(), hasLength(1));
        expect(await doctor(fixture, fix: true), contains('[pass] database.schema'));
      }
      final marker = PostgresInstallation(instance).marker;
      final identity = await marker.readAsString();
      expect(identity, isNotEmpty);
      final backend = await fixture.open();
      expect(await backend.query('SELECT id, epoch, installation_id FROM dartclaw_schema'), [
        {'id': 1, 'epoch': SchemaIdentity.currentEpoch, 'installation_id': identity},
      ]);
      expect(await backend.query("SELECT 1 FROM pg_extension WHERE extname='vector'"), isEmpty);
      await populateTask(backend, 'proof');
      final before = await backend.query('SELECT * FROM tasks');
      expect(before, hasLength(1));
      await backend.close();
      if (provision) {
        await provisionWithInit(fixture, beforeProvision: () => fail('repeat init reprovisioned'));
      } else {
        expect(await doctor(fixture, fix: true), contains('[pass] database.schema'));
      }
      final reopened = await fixture.open();
      expect(await marker.readAsString(), identity);
      expect(await reopened.query('SELECT * FROM tasks'), before);
      final inventory = await snapshot(instance);
      if (provision) {
        await expectLater(
          provisionWithInit(fixture, beforeProvision: () => fail('busy init reprovisioned')),
          throwsA(isA<StorageException>().having((e) => e.message, 'owner', contains('Another DartClaw'))),
        );
      }
      expect(await doctor(fixture, fix: true), contains('Another DartClaw'));
      expect(await doctor(fixture), contains('[pass] database.schema'));
      expect(await snapshot(instance), inventory);
      expect(await reopened.query('SELECT * FROM tasks'), before);
    }
  });

  test('cleanup preview and standalone workflow status run beside a serving owner', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final settings = installationConfig(fixture);
    final owner = await buildInstalledOwner(await fixture.open(initialize: true), settings);
    addTearDown(owner.shutdown);

    final preview = await offline(
      settings.copyWith(
        workflow: const WorkflowConfig(
          runtimeArtifactsRetention: WorkflowRuntimeArtifactsRetentionConfig(pruneAfterDays: 1),
        ),
      ),
      'cleanup',
    );
    expect(preview, stringContainsInOrder(['Workflow Runtime-Artifacts Retention', 'exit=0']));

    final store = await FileExecutionStore.open(settings.standaloneExecutionPath);
    try {
      final now = DateTime.utc(2026, 9, 9);
      await FileWorkflowRunRepository(store).insert(
        WorkflowRun(
          id: 'concurrent-status-run',
          definitionName: 'live-status',
          status: WorkflowRunStatus.completed,
          startedAt: now,
          updatedAt: now,
          completedAt: now,
          definitionJson: const {'steps': <Object>[]},
        ),
      );
    } finally {
      await store.close();
    }
    final lines = <String>[];
    final runner = CommandRunner<void>('dartclaw', 'test')
      ..addCommand(
        WorkflowStatusCommand(
          standaloneOnly: true,
          config: settings,
          writeLine: lines.add,
          exitFn: (code) => throw StateError('Unexpected workflow status exit($code)'),
        ),
      );
    await runner.run(['status', 'concurrent-status-run']);
    expect(lines, contains(contains('Workflow Run: concurrent-status-run')));
    expect(lines, contains(contains('Status:      completed')));

    final task = await owner.taskService.create(
      id: 'owner-after-clients',
      title: 'Serving owner remains active',
      description: 'Sanctioned clients did not take or release its lock.',
      origin: const RunOrigin(surface: 'web'),
    );
    expect((await owner.taskService.get(task.id))?.title, task.title);
    expect(await offline(settings, 'cleanup --enforce'), contains('serving instance owns'));
  });
}

Future<DartclawRuntime> buildInstalledOwner(PostgresBackend backend, DartclawConfig config) async {
  await seedCanonicalMemory(config.workspaceDir);
  return DartclawRuntime.build(
    config,
    dataDir: config.server.dataDir,
    port: 0,
    harnessFactory: HarnessFactory()..register('claude', (_) => FakeAgentHarness()),
    taskBackendFactory: (_) async => backend,
    stderrLine: (_) {},
    exitFn: (code) => throw StateError('Unexpected serving exit($code)'),
    resolvedConfigPath: p.join(config.server.dataDir, 'dartclaw.yaml'),
    messageRedactor: MessageRedactor(),
    resolvedAssets: const ResolvedAssets.embedded(),
    providerAuthPreflight: FakeProviderAuthPreflight(),
  );
}
