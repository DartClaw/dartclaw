import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/src/api/session_conversation_routes.dart';
import 'package:dartclaw_runtime/src/auth/request_auth_context.dart';
import 'package:dartclaw_runtime/src/templates/loader.dart';
import 'package:dartclaw_runtime/src/web/web_routes.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeCodexProcess, FakeProjectService;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart';
import '../test_utils.dart';
import 'compaction_observation_fixture.dart';
import 'context_readings_fixture.dart';

void main() {
  test('chat and session details only show a live occupancy', () async {
    initTemplates(await resolveTemplatesDir());
    addTearDown(resetTemplates);
    final bus = EventBus();
    addTearDown(bus.dispose);
    final fixture = ContextReadingsFixture(bus);
    final session = await fixture.sessions.createSession();
    final projects = FakeProjectService(
      projects: [
        Project(
          id: 'preview',
          name: 'Preview',
          remoteUrl: '',
          localPath: fixture.root.path,
          status: ProjectStatus.ready,
          createdAt: DateTime.utc(2026),
        ),
      ],
    );
    final active = webRoutes(fixture.sessions, fixture.messages, turns: fixture.turns, projectService: projects);
    final restarted = webRoutes(fixture.sessions, fixture.messages, projectService: projects);
    Future<String> render(Handler handler, String suffix) async {
      final response = await handler(Request('GET', Uri.parse('http://localhost/sessions/${session.id}$suffix')));
      expect(response.statusCode, 200);
      return response.readAsString();
    }

    await fixture.turn(session, used: 190001, window: 200000);
    expect(await render(active.call, ''), contains('>95%</span>'));
    expect(await render(active.call, '/info'), contains('190001 tokens'));
    expect(await render(restarted.call, ''), isNot(contains('>95%</span>')));
    final stale = await render(restarted.call, '/info');
    expect(stale, contains('stale · codex'));
    expect(stale, isNot(contains('190001 tokens')));
  });

  test('a restarted worker does not revive measurements from its former threads', () async {
    final bus = EventBus();
    addTearDown(bus.dispose);
    final fixture = ContextReadingsFixture(bus);
    final earlier = await fixture.sessions.createSession();
    final newSession = await fixture.sessions.createSession();
    await fixture.turn(earlier, used: 50000, window: 100000);
    await fixture.harness.stop();
    await fixture.turn(newSession, used: 60000, window: 100000);
    final stale = (await fixture.conversations.snapshot(earlier.id)).telemetry!;
    expect(stale.availability, ContextMeasurementAvailability.stale);
    expect(stale.usagePercent, isNull);
    expect(await fixture.reading(newSession), (60000, 100000));
  });

  test('the published reading is already live at the revision announced to chat', () async {
    final bus = EventBus();
    addTearDown(bus.dispose);
    final fixture = ContextReadingsFixture(bus);
    final session = await fixture.sessions.createSession();
    SessionContextTelemetry? projected;
    fixture.turns.setContextTelemetryObserver((telemetry) async {
      await fixture.conversations.recordTelemetry(telemetry.sessionId, telemetry);
      if (telemetry.availability == ContextMeasurementAvailability.measured) {
        projected = (await fixture.conversations.snapshot(session.id)).telemetry;
      }
    });

    await fixture.turn(session, used: 190001, window: 200000);
    expect(projected?.availability, ContextMeasurementAvailability.measured);
    expect(projected?.usagePercent, fixture.warnings.single.$2);
  });

  test('saving context settings does not revive a stopped thread measurement', () async {
    final bus = EventBus();
    addTearDown(bus.dispose);
    final fixture = ContextReadingsFixture(bus);
    final session = await fixture.sessions.createSession(provider: 'codex');
    final router = Router();
    registerSessionConversationRoutes(
      router,
      sessions: fixture.sessions,
      conversation: fixture.conversations,
      turns: fixture.turns,
    );
    await fixture.turn(session, used: 190001, window: 200000);
    await fixture.harness.stop();
    final snapshot = await fixture.conversations.snapshot(session.id);
    final result = await router.call(
      withAdminAuthContext(
        Request(
          'PATCH',
          Uri.parse('http://localhost/api/sessions/${session.id}/context'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({
            'conversation_revision': snapshot.revision,
            'project_id': null,
            'directory': fixture.root.path,
            'provider': 'codex',
          }),
        ),
      ),
    );
    final body = await result.readAsString();
    expect(result.statusCode, 200, reason: body);
    final applied = jsonDecode(body) as Map<String, dynamic>;
    expect(applied['telemetry'], containsPair('availability', 'stale'));
    expect(applied['effective_context'], containsPair('usage', ''));
  });

  test('a withheld context cannot publish a warning for its retired measurement', () async {
    final bus = EventBus();
    addTearDown(bus.dispose);
    final fixture = ContextReadingsFixture(bus, redactor: MessageRedactor()..registerLiterals(['private-marker']));
    final session = await fixture.sessions.createSession();

    final outcome = await fixture.turn(session, used: 190001, window: 200000, response: 'private-marker');
    expect(outcome.responseText, isNot(contains('private-marker')));
    expect(await fixture.reading(session), (null, null));
    expect(fixture.warnings, isEmpty);
  });

  test('isolates readings warning and capture across live contexts', () async {
    final bus = EventBus();
    addTearDown(bus.dispose);
    final events = <CompactionCaptureEvent>[];
    final subscription = bus.on<CompactionCaptureEvent>().listen(events.add);
    addTearDown(subscription.cancel);
    final (:corpus, :writer) = await createCaptureWriter();
    final fixture = ContextReadingsFixture(bus, writeCapture: writer);
    final a = await fixture.sessions.createSession();
    final b = await fixture.sessions.createSession();

    await fixture.turn(a, used: 190001, window: 200000);
    await fixture.turn(b, used: 20000, window: 100000);
    expect(await fixture.reading(a), (190001, 200000));
    expect(await fixture.reading(b), (20000, 100000));
    expect(fixture.warnings, [(a.id, 95)]);

    await fixture.turn(b);
    expect(await fixture.reading(b), (null, null));
    expect(fixture.warnings, [(a.id, 95)]);

    await fixture.turn(b, used: 95000, window: 100000);
    expect(await fixture.reading(b), (95000, 100000));
    expect(fixture.warnings, [(a.id, 95), (b.id, 95)]);
    expect((await fixture.conversations.snapshot(b.id)).telemetry?.usagePercent, fixture.warnings.last.$2);
    expect(fixture.wire.opened, hasLength(2));
    final captures = (await corpus.readCorpus()).observations.expand((document) => document.observations);
    expect(captures.map((entry) => entry.provenance.sessionRef), unorderedEquals([a.id, b.id]));
    final originalContext = events.firstWhere((e) => e.sessionId == a.id).contextId;

    await fixture.turn(
      a,
      before: (process, thread, turn) {
        emitCompaction(process, thread, turn, 'cycle-a');
      },
    );
    await fixture.turn(b, used: 95000, window: 100000);
    expect(events.where((e) => e.sessionId == b.id && e.status == CompactionCaptureStatus.saved), hasLength(1));
    await fixture.turn(a, used: 190001, window: 200000);
    expect(events.where((e) => e.sessionId == a.id && e.status == CompactionCaptureStatus.saved), hasLength(2));

    await fixture.runner.resetSessionContinuity(a.id);
    await fixture.turn(a, before: (process, _, turnId) => emitCompaction(process, 'thread-1', turnId, 'late'));
    expect(await fixture.reading(a), (null, null));
    expect(await fixture.reading(b), (95000, 100000));
    await fixture.turn(a, used: 190001, window: 200000);
    expect(fixture.warnings, [(a.id, 95), (b.id, 95), (a.id, 95)]);
    expect(events.last.contextId, isNot(originalContext));
  });

  test('projects root measurement independently of billable usage', () async {
    final bus = EventBus();
    addTearDown(bus.dispose);
    final captures = <CompactionCaptureEvent>[];
    final subscription = bus.on<CompactionCaptureEvent>().listen(captures.add);
    addTearDown(subscription.cancel);
    final (:writer, corpus: _) = await createCaptureWriter();
    final fixture = ContextReadingsFixture(bus, writeCapture: writer);
    final session = await fixture.sessions.createSession();
    final traceFile = File(
      await resolveWorkspacePath(
        'packages',
        'dartclaw_core',
        'test/harness/fixtures/codex_subagent_usage_frames.jsonl',
      ),
    );
    final trace = [for (final line in await traceFile.readAsLines()) jsonDecode(line) as Map<String, dynamic>];
    final root = (trace.first['params'] as Map<String, dynamic>)['threadId'];
    final end = trace.indexWhere(
      (frame) => frame['method'] == 'turn/completed' && (frame['params'] as Map<String, dynamic>)['threadId'] == root,
    );
    void replay(FakeCodexProcess process, String thread, String turn, Iterable<Map<String, dynamic>> frames) {
      for (final frame in frames) {
        final params = frame['params'] as Map<String, dynamic>;
        final isRoot = params['threadId'] == root;
        final turnBody = params['turn'] as Map<String, dynamic>?;
        final child = params['thread'] as Map<String, dynamic>?;
        process.emitLine({
          ...frame,
          'params': {
            ...params,
            if (isRoot) 'threadId': thread,
            if (isRoot && params.containsKey('turnId')) 'turnId': turn,
            if (isRoot && turnBody != null) 'turn': {...turnBody, 'id': turn},
            if (child != null && child['parentThreadId'] == root) 'thread': {...child, 'parentThreadId': thread},
          },
        });
      }
    }

    final first = await fixture.turn(
      session,
      before: (process, thread, turn) => replay(process, thread, turn, trace.take(end + 1)),
      settle: false,
    );
    expect((first.inputTokens, first.cacheReadTokens, first.outputTokens), (118446, 1265280, 20137));
    final next = await fixture.turn(
      session,
      before: (process, thread, turn) => replay(process, thread, turn, trace.skip(end + 1)),
      settle: false,
    );
    expect(await fixture.reading(session), (66833, 258400));
    expect((next.inputTokens, next.cacheReadTokens, next.outputTokens), (3345, 63488, 74));
    expect(fixture.warnings, isEmpty);

    await fixture.turn(session, used: 45000, window: 60000);
    expect(fixture.warnings, isEmpty, reason: 'A reserve capture can occur below 80%');
    expect(captures.last.status, CompactionCaptureStatus.saved);
    final beforeWarning = captures.length;
    await fixture.turn(session, used: 81000, window: 1000000);
    expect(fixture.warnings, isEmpty);
    await fixture.turn(session, used: 162000, window: 200000);
    expect(fixture.warnings, [(session.id, 81)]);
    expect(captures, hasLength(beforeWarning));

    await fixture.turn(
      session,
      used: 10000,
      window: 100000,
      before: (process, thread, turn) => process.emitLine({
        'method': 'thread/tokenUsage/updated',
        'params': {
          'threadId': thread,
          'turnId': turn,
          'tokenUsage': {
            'last': {'inputTokens': 95000.5},
            'modelContextWindow': 100000,
          },
        },
      }),
    );
    expect(await fixture.reading(session), (null, null));
    expect(fixture.warnings, [(session.id, 81)]);
    expect(captures.last.status, CompactionCaptureStatus.unavailable);
  });
}
