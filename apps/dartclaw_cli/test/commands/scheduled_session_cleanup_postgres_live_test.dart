@Tags(['integration'])
library;

import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show ScheduledJob, ScheduleType;
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:test/test.dart';

import 'installation_live_support.dart';

void main() {
  test('offline enforcing cleanup preserves effective pinned keys and unknown receivers without dispatch', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final config = installationConfig(fixture);
    final pinned = AgentWorkspace.managed(
      agentId: 'weekly',
      dataDir: fixture.root.path,
      ownerWorkspaceDir: config.workspaceDir,
    );
    final key = ScheduledJob(
      id: 'memory-journal:weekly',
      workspace: pinned,
      scheduleType: ScheduleType.interval,
      intervalMinutes: 10080,
    ).sessionKey;
    final agent = AgentDefinition(id: 'weekly', description: 'fixture', prompt: 'fixture', workspace: pinned);
    final settings = config.copyWith(
      agent: AgentConfig(provider: 'claude', definitions: [agent]),
      memory: MemoryConfig(journalEnabled: true, journalSchedule: '0 2 * * 1'),
      scheduling: const SchedulingConfig(
        jobs: [
          {'id': 'hot', 'schedule': '0 2 * * 1', 'prompt': 'synthetic'},
          {'name': 'named', 'schedule': '0 2 * * 1', 'prompt': 'synthetic'},
        ],
      ),
      sessions: SessionConfig(
        maintenanceConfig: const SessionMaintenanceConfig(pruneAfterDays: 1, maxSessions: 1, cronRetentionHours: 1),
      ),
    );
    final owner = PostgresConversations(db, language: 'simple');
    final sessions = SessionService(baseDir: config.sessionsDir, conversations: owner);
    final keys = <String, String>{
      'journal': key,
      for (final key in ['hot', 'named', 'removed', 'spent', 'unsettled']) key: SessionKey.cronSession(jobId: key),
    };
    final ids = <String, String>{};
    for (final entry in keys.entries) {
      final item = await sessions.getOrCreateByKey(
        entry.value,
        type: SessionType.cron,
        workspace: entry.key == 'journal' ? pinned : null,
      );
      ids[entry.key] = item.id;
      await db.execute('UPDATE sessions SET metadata=? WHERE id=?', [
        jsonEncode(item.copyWith(updatedAt: DateTime.now().subtract(const Duration(days: 80))).toJson()),
        item.id,
      ]);
    }
    final ownerFires = ScheduleFires(db);
    final id = (await ownerFires.enqueue(
      jobId: 'unsettled',
      definition: 'synthetic',
      destination: 'consumer',
      sessionKey: keys['unsettled']!,
      once: false,
    ))!;
    await ownerFires.claim(id, 'execution');
    await ownerFires.reconcile();
    final observer = await fixture.observe();
    await db.close();
    expect(await offline(settings, 'cleanup --enforce'), contains('exit=0'));
    expect(
      (await observer.query('SELECT id FROM sessions')).map((row) => row['id']),
      unorderedEquals([ids['journal'], ids['hot'], ids['named'], ids['unsettled']]),
    );
    expect((await observer.query('SELECT * FROM schedule_fires')).single['state'], 'uncertain');
    expect(await observer.query('SELECT * FROM prompt_job_runs'), isEmpty);
    expect(await offline(settings, 'cleanup --enforce'), contains('exit=0'));
    expect((await observer.query('SELECT id FROM sessions')), hasLength(4));
  });

  test('reports the effective mode on an installation without work', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    await (await fixture.open(initialize: true)).close();
    final config = installationConfig(fixture);
    final enforcing = config.copyWith(
      sessions: SessionConfig(maintenanceConfig: const SessionMaintenanceConfig(mode: MaintenanceMode.enforce)),
    );
    for (final (settings, command, mode) in [
      (enforcing, 'cleanup', 'enforce (config)'),
      (enforcing, 'cleanup --dry-run', 'warn (--dry-run override)'),
      (config, 'cleanup --enforce', 'enforce (--enforce override)'),
    ]) {
      expect(
        await offline(settings, command),
        stringContainsInOrder(['Session Maintenance Report', mode, 'Sessions:', 'No actions needed.', 'exit=0']),
        reason: command,
      );
    }
  });
}
