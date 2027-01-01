@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:test/test.dart';

import '../scheduling/schedule_service_fixtures.dart';

void main() {
  test('scheduled resets rotate only active nonempty routes and cleanup rechecks the effective keys', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final store = PostgresConversations(db, language: 'simple');
    final sessions = SessionService(baseDir: fixture.root.path, conversations: store);
    final messages = MessageService(
      baseDir: fixture.root.path,
      conversations: store,
      retentionForSession: sessions.retentionFor,
    );
    addTearDown(messages.dispose);
    final workspace = AgentWorkspace(agentId: 'weekly', directory: fixture.root.path);
    int calls = 0;
    ScheduledJob job(String id, {AgentWorkspace? pin, bool once = false, bool block = false}) => ScheduledJob(
      id: id,
      scheduleType: once ? ScheduleType.once : ScheduleType.interval,
      intervalMinutes: once ? null : 60 * 24 * 7,
      onceAt: once ? DateTime.now().add(const Duration(days: 2)) : null,
      workspace: pin,
      isConfigDeclared: true,
      onExecute: () async {
        calls++;
        if (block) throw const FormatException('unknown callback outcome');
        return 'settled';
      },
    );
    final weekly = job('weekly', pin: workspace);
    final once = job('spent', once: true);
    final added = job('hot');
    final removed = job('gone');
    final open = job('open', block: true);
    final service = ScheduleService(
      turns: ConfigurableTurnManager(),
      sessions: sessions,
      jobs: [weekly, once, removed, open],
      writer: db.writer,
      fires: ScheduleFires(db),
    )..start();
    addTearDown(service.stop);
    for (final item in [once, weekly, removed, open]) {
      await service.executeJobForTesting(item);
    }
    service.replaceConfigJobs([weekly, added]);
    await service.executeJobForTesting(added);
    expect(calls, 5);
    expect(await db.query('SELECT id FROM prompt_job_runs'), isEmpty);
    final previous = (await sessions.getByKey(weekly.sessionKey))!;
    expect(previous.channelKey, isNot(SessionKey.cronSession(jobId: weekly.id)));
    expect(previous.workspace, workspace);
    await messages.insertMessage(sessionId: previous.id, role: 'user', content: 'synthetic weekly');
    final spent = (await sessions.getByKey(once.sessionKey))!;
    final pending = (await sessions.getByKey(open.sessionKey))!;
    final live = (await sessions.getByKey(added.sessionKey))!;
    final orphan = (await sessions.getByKey(removed.sessionKey))!;
    final stale = await sessions.getOrCreateByKey(SessionKey.cronSession(jobId: 'stale'), type: SessionType.cron);
    final timed = SessionResetService(sessions: sessions, messages: messages, resetHour: 4, idleTimeoutMinutes: 1)
      ..canRotateScheduled = service.canRotate;
    addTearDown(timed.dispose);
    await timed.runDailyReset();
    final successor = (await sessions.getByKey(weekly.sessionKey))!;
    expect(successor.id, isNot(previous.id));
    expect(successor.workspace, workspace);
    expect(successor.type, SessionType.cron);
    expect((await sessions.getSession(previous.id))!.type, SessionType.archive);
    await timed.runDailyReset();
    for (final entry in [successor, spent, pending, live, orphan, stale]) {
      await timed.runIdleReset(entry.id);
      await timed.runIdleReset(entry.id);
      expect((await sessions.getByKey(entry.channelKey!))!.id, entry.id);
    }
    await messages.insertMessage(sessionId: successor.id, role: 'user', content: 'Second lifetime');
    final staleReset = Completer<void>();
    final waiting = Completer<void>();
    timed.bindSessionContinuityResetter((id) async {
      waiting.complete();
      await staleReset.future;
    });
    final delayed = timed.runIdleReset(successor.id);
    await waiting.future;
    final revision = (await sessions.getConversationState(successor.id)).revision;
    await sessions.rotateCurrent(successor, expectedRevision: revision, archiveTitle: 'winner');
    final winner = (await sessions.getByKey(weekly.sessionKey))!;
    staleReset.complete();
    await delayed;
    expect((await sessions.getByKey(weekly.sessionKey))!.id, winner.id);
    expect(winner.workspace, workspace);
    expect((await sessions.listSessions(types: SessionType.values)), hasLength(8));
    expect(await db.query('SELECT * FROM conversation_chunks WHERE session_id=?', [previous.id]), isEmpty);

    for (final item in [winner, spent, pending, live, orphan, stale]) {
      await db.execute('UPDATE sessions SET metadata=? WHERE id=?', [
        jsonEncode(item.copyWith(updatedAt: DateTime.now().subtract(const Duration(days: 75))).toJson()),
        item.id,
      ]);
    }
    final scheduled = SessionMaintenanceService(
      sessions: sessions,
      config: const SessionMaintenanceConfig(
        pruneAfterDays: 1,
        maxSessions: 1,
        cronRetentionHours: 1,
        mode: MaintenanceMode.enforce,
      ),
      activeChannelKeys: const {},
      activeJobIds: const {},
      scheduler: service,
    );
    // The configuration or claim can change while the cron candidate list is being scanned.
    final candidate = (await sessions.getSession(orphan.id))!;
    final hold = await ScheduleFires(db)
        .enqueue(jobId: 'late', definition: 'def', destination: 'dest', sessionKey: orphan.channelKey!, once: false);
    expect(await sessions.expireCron(candidate, protect: (_) => false), 0);
    expect((await sessions.getSession(orphan.id))!.type, SessionType.cron);
    await ScheduleFires(db).settleUnsent(hold!, 'skipped');
    expect(await sessions.expireCron(candidate, protect: (_) => true), 0);
    expect(await sessions.expireCron(orphan, protect: (_) => false), 0);
    final report = await scheduled.run();
    expect(report.warnings, isEmpty);
    for (final id in [winner.id, live.id, pending.id]) {
      expect(await sessions.getSession(id), isNotNull);
      expect(report.actions.where((a) => a.sessionId == id), isEmpty);
    }
    for (final expired in [spent, orphan, stale]) {
      expect(await sessions.getSession(expired.id), isNull);
    }
    expect(calls, 5);
  });
}
