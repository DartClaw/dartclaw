import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/behavior/behavior_file_service.dart';
import 'package:dartclaw_runtime/src/runtime/channel_agent_binding.dart';
import 'package:dartclaw_runtime/src/session/session_reset_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show InMemorySessionService;
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

ConfigDelta _sessionsDelta(int resetHour, {int idleTimeoutMinutes = 0}) => ConfigDelta(
  previous: const DartclawConfig.defaults(),
  current: DartclawConfig(
    sessions: SessionConfig(resetHour: resetHour, idleTimeoutMinutes: idleTimeoutMinutes),
  ),
  changedKeys: const {'sessions.*'},
);

SessionResetService _service({required int resetHour, int idleTimeoutMinutes = 0}) => SessionResetService(
  sessions: _ThrowingSessionService(),
  messages: _ThrowingMessageService(),
  resetHour: resetHour,
  idleTimeoutMinutes: idleTimeoutMinutes,
);

void main() {
  test('rolls eligible sessions at configured local boundaries', () {
    fakeAsync((async) {
      final sessions = InMemorySessionService();
      const thread = 'native-thread';
      final team = SessionKey.groupShared(
        agentId: 'team-agent',
        channelType: 'slack',
        groupId: 'team',
        threadId: thread,
      );
      const workspace = AgentWorkspace(agentId: 'team-agent', directory: '/test/managed');
      final binding = ChannelAgentBinding(
        definition: const AgentDefinition(
          id: 'team-agent',
          description: 'fixture',
          prompt: 'fixture',
          workspace: workspace,
        ),
        providerId: 'codex',
        policy: const ExecutionPolicy.host(),
        behavior: BehaviorFileService(workspaceDir: workspace.directory),
      );
      final solo = SessionKey.dmPerChannelContact(channelType: 'signal', peerId: 'solo');
      const idle = Duration(minutes: 2);
      final clock = async.getClock(DateTime(2026, 12, 15, 3, 59));
      DartclawConfig load(int? hour, {bool enforce = false}) => DartclawConfig.load(
        configPath: 'dartclaw.yaml',
        fileReader: (path) => path == 'dartclaw.yaml'
            ? 'sessions:\n  idle_timeout_minutes: 2\n'
                  '${hour == null ? '' : '  reset_hour: $hour\n'}'
                  '${enforce ? '  maintenance:\n    mode: enforce\n' : ''}'
            : null,
        env: const {'HOME': '/tmp'},
      );
      T resolved<T>(Future<T> future) {
        late T result;
        future.then((value) => result = value);
        async.flushMicrotasks();
        return result;
      }

      final initial = load(null, enforce: true);
      final timer = SessionResetService(
        sessions: sessions,
        messages: _EmptyHistory(),
        resetHour: initial.sessions.configuredResetHour,
        idleTimeoutMinutes: initial.sessions.idleTimeoutMinutes,
        clock: clock.now,
      );
      addTearDown(timer.dispose);
      final notifier = ConfigNotifier(initial)..register(timer);
      timer.bindChannelResolver(
        (session, _, _) => (binding: session.channelKey == team ? binding : null, dmRoute: null),
      );
      final original = resolved(getOrCreateChannelSession(sessions, team, binding, dmRoute: null));
      final single = resolved(sessions.getOrCreateByKey(solo, type: SessionType.channel));
      final web = resolved(sessions.createSession());
      final busyKey = SessionKey.dmPerChannelContact(channelType: 'signal', peerId: 'busy');
      final busy = resolved(sessions.getOrCreateByKey(busyKey, type: SessionType.channel));
      timer.bindSessionContinuityResetter((id) async {
        if (id == busy.id) throw BusyTurnException('Turn in progress', isSameSession: true);
      });
      timer.start();
      async.elapse(const Duration(minutes: 1));
      expect(resolved(sessions.getByKey(team))?.id, original.id);
      final firstSolo = resolved(sessions.getByKey(solo))!;
      expect(firstSolo.id, isNot(single.id));

      // An explicit 4 changes only the operator's intent when the numerical hour is unchanged.
      expect(notifier.reload(load(4, enforce: true))?.changedKeys, contains('sessions.*'));
      async.elapse(const Duration(days: 1));
      final secondTeam = resolved(sessions.getByKey(team))!;
      final secondSolo = resolved(sessions.getByKey(solo))!;
      expect(secondTeam.id, isNot(original.id));
      expect(secondSolo.id, isNot(firstSolo.id));
      expect(resolved(sessions.getByKey(busyKey))?.id, busy.id);

      notifier.reload(load(-1));
      async.elapse(const Duration(days: 1));
      expect(resolved(sessions.getByKey(team))?.id, secondTeam.id);
      expect(resolved(sessions.getByKey(solo))?.id, secondSolo.id);
      timer.touchActivity(secondTeam.id);
      async.elapse(idle);
      final idleReplacement = resolved(sessions.getByKey(team))!;
      expect(idleReplacement.id, isNot(secondTeam.id));
      expect(idleReplacement.workspace, workspace);
      expect(idleReplacement.provider, 'codex');
      expect(idleReplacement.executionMode, ExecutionMode.host);
      expect(resolved(sessions.getSession(web.id))?.type, SessionType.user);

      notifier.reload(load(null));
      final afterIdle = resolved(sessions.getByKey(team))!.id;
      final beforeEnabled = resolved(sessions.getByKey(solo))!.id;
      async.elapse(const Duration(days: 1));
      expect(resolved(sessions.getByKey(team))?.id, afterIdle);
      expect(resolved(sessions.getByKey(solo))?.id, isNot(beforeEnabled));
    });
  });
  group('SessionResetService daily reset', () {
    test('an hour in range arms one daily timer that fires within a day', () {
      fakeAsync((async) {
        final service = _service(resetHour: 4)..start();
        addTearDown(service.dispose);

        expect(async.pendingTimers.single.duration, lessThanOrEqualTo(const Duration(days: 1)));
      });
    });

    test('a negative hour arms nothing, so keyed sessions are never archived on a schedule', () {
      fakeAsync((async) {
        final service = _service(resetHour: -1)..start();
        addTearDown(service.dispose);

        expect(async.pendingTimers, isEmpty);
        // The service doubles throw on every call, so a fired reset would surface here.
        async.elapse(const Duration(days: 2));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('reconfigure to a negative hour cancels the armed timer', () {
      fakeAsync((async) {
        final service = _service(resetHour: 4)..start();
        addTearDown(service.dispose);
        expect(async.pendingTimers, hasLength(1));

        service.reconfigure(_sessionsDelta(-1));

        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(days: 2));
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('reconfigure away from a negative hour arms the timer that was never started', () {
      fakeAsync((async) {
        final service = _service(resetHour: -1)..start();
        addTearDown(service.dispose);
        expect(async.pendingTimers, isEmpty);

        service.reconfigure(_sessionsDelta(4));

        expect(async.pendingTimers.single.duration, lessThanOrEqualTo(const Duration(days: 1)));
      });
    });

    test('reconfigure before start arms nothing', () {
      fakeAsync((async) {
        final service = _service(resetHour: -1);
        addTearDown(service.dispose);

        service.reconfigure(_sessionsDelta(4));

        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  group('SessionResetService idle timeout', () {
    test('a disabled daily reset leaves the idle timer arming as configured', () {
      fakeAsync((async) {
        final service = _service(resetHour: -1, idleTimeoutMinutes: 30)..start();
        addTearDown(service.dispose);

        service.touchActivity('session-a');

        expect(async.pendingTimers.single.duration, const Duration(minutes: 30));
      });
    });

    test('a disabled idle timeout still arms nothing under a disabled daily reset', () {
      fakeAsync((async) {
        final service = _service(resetHour: -1)..start();
        addTearDown(service.dispose);

        service.touchActivity('session-a');

        expect(async.pendingTimers, isEmpty);
      });
    });
  });
}

class _ThrowingSessionService implements SessionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(invocation.memberName.toString());
}

class _ThrowingMessageService implements MessageService {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError(invocation.memberName.toString());
}

class _EmptyHistory extends _ThrowingMessageService {
  @override
  Future<List<Message>> getMessagesPrefix(String sessionId, {required int count}) async => [];
}
