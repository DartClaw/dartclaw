@Tags(['integration'])
library;

import 'dart:convert';

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show DatabaseWorkflowRunRepository, WorkflowRun;

import 'package:dartclaw_cli/src/commands/config_loader.dart';

import 'installation_live_support.dart';
import 'installed_server_fixture.dart';

import 'postgres_sanctioned_clients_live_test.dart' show buildInstalledOwner;

void main() {
  test('preserves retention boundaries under the serving and offline writer', () async {
    for (final (days, cap, hours, reason) in [
      (2, 0, 0, 'stale'),
      (0, 1, 0, 'count_cap'),
      (0, 0, 24, 'cron_retention'),
    ]) {
      for (final scheduled in [false, true]) {
        final fixture = await TestPostgresInstallation.create(addTearDown);
        final db = await fixture.open(initialize: true);
        final policy = SessionMaintenanceConfig(
          pruneAfterDays: days,
          maxSessions: cap,
          cronRetentionHours: hours,
          mode: MaintenanceMode.enforce,
        );
        final base = installationConfig(fixture);
        final pin = AgentWorkspace.managed(
          agentId: 'weekly',
          dataDir: fixture.root.path,
          ownerWorkspaceDir: base.workspaceDir,
        );
        final route = ScheduledJob(
          id: 'memory-journal:weekly',
          workspace: pin,
          scheduleType: ScheduleType.interval,
          intervalMinutes: 10080,
        );
        final settings = base.copyWith(
          agent: AgentConfig(
            provider: 'claude',
            definitions: [AgentDefinition(id: 'weekly', description: 'fixture', prompt: 'fixture', workspace: pin)],
          ),
          channels: const ChannelConfig(
            channelConfigs: {
              'whatsapp': {'enabled': true},
            },
          ),
          memory: MemoryConfig(journalEnabled: true, journalSchedule: '0 2 * * 1'),
          sessions: SessionConfig(maintenanceConfig: policy),
        );
        final sessions = SessionService(
          baseDir: settings.sessionsDir,
          conversations: PostgresConversations(db, language: 'simple'),
        );
        Future<Session> aged(SessionType type, String key, int age, {AgentWorkspace? workspace}) async {
          final session = await sessions.getOrCreateByKey(key, type: type, workspace: workspace);
          if (key == 'old') {
            final messages = MessageService(
              baseDir: settings.sessionsDir,
              conversations: PostgresConversations(db, language: 'simple'),
            );
            await messages.insertMessage(sessionId: session.id, role: 'user', content: 'archived original');
            await messages.dispose();
          }
          await db.execute('UPDATE sessions SET metadata=? WHERE id=?', [
            jsonEncode(session.copyWith(updatedAt: DateTime.now().subtract(Duration(hours: age))).toJson()),
            session.id,
          ]);
          return session;
        }

        final old = hours == 0
            ? await aged(SessionType.user, 'old', 120)
            : await aged(SessionType.cron, SessionKey.cronSession(jobId: 'expired'), 120);
        final recent = hours == 0
            ? await aged(SessionType.user, 'recent', 4)
            : await aged(SessionType.cron, SessionKey.cronSession(jobId: 'recent'), 4);
        final busy = await aged(SessionType.user, 'busy', 260);
        await TurnStateStore.postgres(db).set(busy.id, 'working', DateTime.now().toUtc());
        final protected = [
          busy,
          await aged(SessionType.main, 'main', 260),
          await aged(SessionType.task, 'task:live', 260),
          await aged(SessionType.channel, 'agent:bot:whatsapp:123', 260),
          await aged(SessionType.cron, route.sessionKey, 260, workspace: pin),
        ];
        await db.close();
        final observer = await fixture.observe();
        final initial = await databaseSnapshot(observer);
        final preview = await offline(settings, 'cleanup --dry-run');
        expect(preview, contains('Planned: ${old.id} $reason'));
        expect(preview, isNot(contains('Planned: ${recent.id}')));
        for (final keep in protected) {
          expect(preview, isNot(contains(keep.id)));
        }
        expect(await databaseSnapshot(observer), initial);
        if (scheduled) {
          final serving = await fixture.open();
          final runtime = await buildInstalledOwner(serving, settings);
          try {
            final job = runtime.scheduleService!.jobsForTesting.singleWhere((job) => job.id == 'session-maintenance');
            final owned = await databaseSnapshot(observer);
            expect(await offline(settings, 'cleanup --enforce'), contains('exit=1'));
            expect(await databaseSnapshot(observer), owned);
            await TurnStateStore.postgres(serving).set(busy.id, 'working', DateTime.now().toUtc());
            final note = await job.onExecute!();
            expect(note, contains(hours == 0 ? 'archived=1' : 'deleted=1'));
            expect(note, contains('Attachments:'));
            expect(note, contains('PostgreSQL:'));
          } finally {
            await runtime.shutdown();
          }
        } else {
          expect(await offline(settings, 'cleanup --enforce'), contains('Applied: ${old.id} $reason'));
        }
        final survivors = SessionService(
          baseDir: settings.sessionsDir,
          conversations: PostgresConversations(observer, language: 'simple'),
        );
        for (final item in [recent, ...protected]) {
          expect((await survivors.getSession(item.id))?.type, item.type);
        }
        expect((await survivors.getSession(old.id))?.type, hours == 0 ? SessionType.archive : null);
        if (hours == 0) {
          final messages = MessageService(
            baseDir: settings.sessionsDir,
            conversations: PostgresConversations(observer, language: 'simple'),
          );
          expect((await messages.getMessages(old.id)).single.content, 'archived original');
          await messages.dispose();
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('accounts for measured and residual copies by store', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final config = installationConfig(fixture);
    final sessions = SessionService(
      baseDir: config.sessionsDir,
      conversations: PostgresConversations(db, language: 'simple'),
    );
    final audit = File(p.join(fixture.root.path, 'audit-2026-01-02.ndjson'));
    await audit.writeAsString('audit-private-marker');
    final store = PostgresAttachments(db);
    final ids = [
      '10000000-0000-4000-8000-000000000001',
      '10000000-0000-4000-8000-000000000002',
      '10000000-0000-4000-8000-000000000003',
    ];
    final files = <File>[];
    for (final id in ids) {
      final session = await sessions.createSession();
      final bytes = utf8.encode('private-marker-$id');
      await store.stage(session.id, {
        'id': id,
        'owner': 'draft',
        'filename': 'never-expose-me',
        'size': bytes.length,
        'digest': 'sha256:${sha256.convert(bytes)}',
      }, bytes);
      if (id != ids.last) await sessions.deleteSession(session.id);
      files.add(File(p.join(fixture.root.path, 'attachments', id)));
    }
    await files[1].writeAsString('changed');
    await db.close();
    final observer = await fixture.observe();
    final before = await databaseSnapshot(observer);
    final preview = await offline(config, 'cleanup --dry-run');
    expect(preview, contains('Attachments:'));
    expect(preview, contains('removed=0'));
    expect(await databaseSnapshot(observer), before);
    final originals =
        (await observer.query('''SELECT sum(pg_total_relation_size(oid))::bigint AS bytes FROM pg_class
      WHERE relnamespace=current_schema()::regnamespace AND relname IN ('sessions','messages','conversation_work',
        'conversation_records','conversation_artifacts','conversation_findings')''')).single['bytes']!
            as int;
    expect(preview, contains('Originals: ${formatByteSize(originals)} retained'));
    final result = await offline(config, 'cleanup --enforce');
    expect(result, contains('exit=1'));
    expect(result, contains('removed=1'));
    expect(result, contains('protected=1'));
    expect(result, contains('pending=1'));
    expect(await files.first.exists(), false);
    expect(await files[1].readAsString(), 'changed');
    expect(await files.last.exists(), true);
    for (final marker in [
      'Originals',
      'Lexical',
      'Vectors',
      'SQL history',
      'Audit',
      'Workspace',
      'Backups',
      'Evidence',
      'Usage',
    ]) {
      expect(result, contains(marker));
    }
    final partitions = await AuditLogReader(dataDir: fixture.root.path).partitions();
    expect(partitions.map((file) => file.path), contains(audit.path));
    expect(result, contains('Audit: ${partitions.length} partitions'));
    expect(await audit.readAsString(), 'audit-private-marker');
    expect(result, isNot(contains('audit-private-marker')));
    expect(result, isNot(contains('never-expose-me')));
    expect(result, isNot(contains('private-marker')));
    final volume = PostgresInstallation(Directory(p.join(fixture.root.path, 'attachments')));
    await secureWriteFile(volume.marker, 'unverified');
    final unavailable = await offline(config, 'cleanup --enforce');
    expect(unavailable, contains('Attachments: unavailable'));
    expect(unavailable, contains('exit=1'));
    expect(await files.last.exists(), true);
  });

  test('cleans eligible artifacts after terminal task deletion', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final base = installationConfig(fixture);
    final tasks = TaskService(DatabaseTaskRepository(db), effects: TaskEffects(db));
    final now = DateTime.now().toUtc();
    final old = now.subtract(const Duration(days: 45));
    final files = <String, File>{};
    Future<void> put(String id, String directory) async {
      final dir = await Directory(directory).create(recursive: true);
      files[id] = await File(p.join(dir.path, 'private-file')).writeAsString(id);
    }

    for (final id in ['deleted', 'kept', 'recent', 'active', 'retryable', 'unverified', 'held']) {
      await put(id, p.join(fixture.root.path, 'tasks', id, 'artifacts'));
      if (id == 'unverified') continue;
      final done = id == 'recent' ? now : old;
      await tasks.create(
        id: id,
        title: 'Task',
        description: 'required',
        configJson: const {'needsWorktree': false},
        now: done.subtract(const Duration(hours: 2)),
      );
      if (id == 'active' || id == 'retryable') {
        await tasks.transition(id, TaskStatus.queued, now: done);
        await tasks.transition(id, TaskStatus.running, now: done);
        if (id == 'retryable') await tasks.transition(id, TaskStatus.failed, now: done);
      } else {
        await tasks.transition(id, TaskStatus.cancelled, now: done);
      }
      await tasks.addArtifact(
        id: 'row-$id',
        taskId: id,
        name: 'private-file',
        kind: ArtifactKind.document,
        path: files[id]!.path,
      );
      if (id == 'held') await TaskEffects(db).claim((await tasks.get(id))!, 'push', 'effect');
    }
    final outside = await fixture.root.createTemp('independent-');
    final external = await File(p.join(outside.path, 'copy')).writeAsString('outside');
    if (!Platform.isWindows) {
      await Link(p.join(files['kept']!.parent.path, 'workspace')).create(outside.path);
    }
    await tasks.delete('deleted');
    final runs = DatabaseWorkflowRunRepository(db);
    final contexts = <File>[];
    for (final (id, state, age) in [
      ('old-run', WorkflowRunStatus.completed, old),
      ('new-run', WorkflowRunStatus.completed, now),
      ('active-run', WorkflowRunStatus.running, old),
      ('resumable', WorkflowRunStatus.failed, old),
    ]) {
      await runs.insert(
        WorkflowRun(
          id: id,
          definitionName: 'test',
          status: state,
          startedAt: age.subtract(const Duration(hours: 1)),
          updatedAt: age,
          completedAt: state.terminal ? age : null,
          origin: const RunOrigin(surface: 'web', starter: 'fixture'),
        ),
      );
      await put(id, p.join(fixture.root.path, 'workflows', 'runs', id, 'runtime-artifacts'));
      contexts.add(await File(p.join(files[id]!.parent.parent.path, 'context.json')).writeAsString('{}'));
    }
    await db.close();
    final watcher = await fixture.observe();
    final before = await databaseSnapshot(watcher);
    final config = base.copyWith(
      tasks: const TaskConfig(artifactRetentionDays: 30),
      sessions: SessionConfig(maintenanceConfig: const SessionMaintenanceConfig(mode: MaintenanceMode.enforce)),
    );
    final policy = config.copyWith(
      workflow: const WorkflowConfig(
        runtimeArtifactsRetention: WorkflowRuntimeArtifactsRetentionConfig(pruneAfterDays: 30),
      ),
    );
    final preview = await offline(policy, 'cleanup --dry-run');
    expect(preview, contains('Planned: deleted artifact_retention'));
    expect(preview, contains('Planned: kept artifact_retention'));
    expect(preview, isNot(contains('Disk reclaimed:')));
    expect(preview, contains('old-run'));
    expect(preview, isNot(contains('resumable')));
    expect(await databaseSnapshot(watcher), before);
    for (final file in files.values) {
      expect(await file.exists(), true);
    }
    final runtime = await buildInstalledOwner(await fixture.open(), config);
    try {
      final job = runtime.scheduleService!.jobsForTesting.singleWhere((job) => job.id == 'session-maintenance');
      expect(await job.onExecute!(), contains('artifacts removed=2'));
    } finally {
      await runtime.shutdown();
    }
    expect(await files['old-run']!.exists(), isTrue);
    final again = await offline(config, 'cleanup --enforce');
    expect(again, isNot(contains('Applied: deleted')));
    expect(again, contains('Task artifacts: removed=0'));
    expect(again, isNot(contains('Applied: kept')));
    expect(await files['old-run']!.exists(), isTrue);
    expect(await watcher.query("SELECT id FROM task_artifacts WHERE task_id='kept'"), isEmpty);
    expect(await watcher.query("SELECT id FROM task_effects WHERE task_id='deleted'"), isNotEmpty);
    expect(await watcher.query("SELECT id FROM tasks WHERE id='kept'"), hasLength(1));
    expect(await watcher.query('SELECT id FROM workflow_runs'), hasLength(4));
    if (!Platform.isWindows) {
      final original = files['old-run']!.parent;
      final held = await original.rename(p.join(original.parent.path, 'hold'));
      final redirect = await Link(original.path).create(outside.path);
      final blocked = await offline(policy, 'cleanup --enforce');
      expect(blocked, contains('exit=1'));
      expect(blocked, contains('held outside'));
      expect(await external.readAsString(), 'outside');
      expect(await redirect.exists(), isTrue);
      await redirect.delete();
      await held.rename(original.path);
    }
    final result = await offline(policy, 'cleanup --enforce');
    expect(result, contains('Disk unlinked:   7 B'));
    for (final entry in files.entries) {
      expect(await entry.value.exists(), !['deleted', 'kept', 'old-run'].contains(entry.key), reason: entry.key);
    }
    for (final item in contexts) {
      expect(await item.readAsString(), '{}');
    }
    expect(await external.readAsString(), 'outside');
    expect(await offline(policy, 'cleanup --enforce'), contains('No runtime-artifacts to prune'));
  });

  // ADR-073 retires size-based deletion on both installed paths.
  test('ignores the former session disk budget', () async {
    await InstalledServer.compile();
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await InstalledServer.create(fixture);
    final yaml = File(p.join(fixture.root.path, 'dartclaw.yaml'));
    await yaml.writeAsString('''
sessions:
  maintenance:
    mode: enforce
    max_disk_mb: 1
    cron_retention_hours: 0
    prune_after_days: 0
    max_sessions: 0
''', mode: FileMode.append);
    await app.start();
    final live = await app.createSession();
    final attachment = await app.turn(live, 'keep this attachment', 'marker' * 180000);
    final artifact = File(p.join(fixture.root.path, 'attachments', attachment['id'] as String));
    await app.close();
    final owner = await fixture.open();
    final originals = PostgresConversations(owner, language: 'english');
    final sessions = SessionService(baseDir: app.sessions.path, conversations: originals);
    final archived = await sessions.createSession();
    await MessageService(
      baseDir: app.sessions.path,
      conversations: originals,
    ).insertMessage(sessionId: archived.id, role: 'user', content: 'archive marker' * 85000);
    await sessions.updateSessionType(archived.id, SessionType.archive);
    await app.sessions.create(recursive: true);
    final legacy = await SessionService(baseDir: app.sessions.path)
        .createSessionWithIdentity(id: archived.id, type: SessionType.archive);
    final file = File(p.join(app.sessions.path, legacy.id, 'draft.data'));
    await file.writeAsBytes(List.filled(1024 * 1024 + 10, 1));
    await owner.close();
    final settings = loadCliConfig(configPath: yaml.path, env: app.environment());
    expect(ConfigMeta.fields, isNot(contains('sessions.maintenance.max_disk_mb')));
    expect(
      jsonEncode(
        const ConfigSerializer().toJson(
          settings,
          runtime: RuntimeConfig(heartbeatEnabled: false, gitSyncEnabled: false, gitSyncPushEnabled: false),
        ),
      ),
      isNot(contains('maxDiskMb')),
    );
    final legacyDisk = await snapshot(app.sessions);
    final observer = await fixture.observe();
    final before = await databaseSnapshot(observer);
    final result = await app.command(['sessions', 'cleanup', '--enforce']);
    expect(result.exitCode, 0, reason: '${result.stdout} ${result.stderr}');
    expect(result.stdout, isNot(contains('disk_budget')));
    expect(await databaseSnapshot(observer), before);
    final runtime = await buildInstalledOwner(await fixture.open(), settings);
    try {
      final job = runtime.scheduleService!.jobsForTesting.singleWhere((job) => job.id == 'session-maintenance');
      expect(await job.onExecute!(), contains('deleted=0'));
    } finally {
      await runtime.shutdown();
    }
    expect(
      (await observer.query('SELECT length(content) AS n FROM messages WHERE session_id=?', [archived.id])).single['n'],
      greaterThan(1024 * 1024),
    );
    expect((await observer.query('SELECT id FROM sessions')).map((row) => row['id']), containsAll([archived.id, live]));
    expect(await artifact.readAsString(), 'marker' * 180000);
    expect(await snapshot(app.sessions), legacyDisk);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
