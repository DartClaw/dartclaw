import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/conversation/session_findings.dart';
import 'package:dartclaw_runtime/src/conversation/turn_completion.dart';
import 'package:dartclaw_runtime/src/scheduling/dreaming_job.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../conversation/provider_continuity_fixture.dart';

void main() {
  test('runs the loaded daily job once and preserves pause on manual fire', () async {
    final fixture = await _Serve.open(enabled: false);
    final off = await fixture.get('/scheduling');
    expect(off, contains('Open Memory settings'));
    expect(off, isNot(contains('hx-post="/scheduling/dreaming/run"')));
    expect((await fixture.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 404);
    expect(await fixture.get('/settings'), contains('memory.dreaming.enabled'));

    final write = await fixture.call('PATCH', '/api/config', body: {'memory.dreaming.enabled': true});
    expect(write.statusCode, 200);
    expect(await write.readAsString(), contains('"pendingRestart":["memory.dreaming.enabled"]'));
    expect(await fixture.get('/scheduling'), contains('Restart required'));
    expect((await fixture.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 404);
    await fixture.restart();
    final scheduler = fixture.scheduler;
    final job = scheduler.jobsForTesting.singleWhere((entry) => entry.id == dreamingJobId);
    expect(job.cronExpression?.expression, dreamingSchedule);
    expect(scheduler.hasJob('memory-journal'), isFalse);
    expect(scheduler.hasJob('memory-curation'), isFalse);
    expect(scheduler.nextFireFor(dreamingJobId), isNotNull);
    final before = await fixture.get('/scheduling');
    expect(before, contains('First run pending'));
    expect(before, contains('Next run'));
    expect(before, contains('Daily ·'));
    expect((await fixture.call('POST', '/api/scheduling/jobs/dreaming/run', authorized: false)).statusCode, 401);
    expect((await fixture.call('POST', '/api/scheduling/jobs/credential-health/run')).statusCode, 404);

    final source = await fixture.runtime.sessionService.createSession();
    await fixture.exchange(source, 'one tool-free decision');
    final timerFirst = scheduler.executeJobForTesting(job);
    await fixture.wire.waitForNextRequest();
    final during = await fixture.get('/scheduling/dreaming');
    expect(during, contains('Running'));
    expect(during, contains('disabled'));
    expect((await fixture.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 409);
    await fixture.wire.replyNext('empty findings', structured: _empty);
    await timerFirst;
    expect(fixture.wire.requests, hasLength(1));
    expect(fixture.db.rows, hasLength(1));

    await fixture.exchange(source, 'next tool-free decision');
    expect((await fixture.call('POST', '/api/scheduling/jobs/dreaming/run')).statusCode, 202);
    await fixture.wire.waitForNextRequest();
    await scheduler.executeJobForTesting(job);
    await fixture.wire.replyNext('empty findings', structured: _empty);
    await fixture.waitForTerminal();
    expect(fixture.wire.requests, hasLength(2));
    expect(fixture.db.rows, hasLength(2));

    expect(
      (await fixture.call('POST', '/api/scheduling/jobs/dreaming/toggle', body: {'status': 'paused'})).statusCode,
      200,
    );
    await fixture.exchange(source, 'third tool-free decision');
    await scheduler.executeJobForTesting(job);
    expect(fixture.wire.requests, hasLength(2));
    expect(scheduler.nextFireFor(dreamingJobId), isNull);
    expect((await fixture.call('POST', '/scheduling/dreaming/run')).statusCode, 200);
    await fixture.wire.replyNext('empty findings', structured: _empty);
    await fixture.waitForTerminal();
    expect(scheduler.isJobPaused(dreamingJobId), isTrue);
    final paused = await fixture.get('/scheduling');
    expect(paused, contains('No findings in reviewed exchanges'));
    expect(paused, contains('Open Memory reviews'));
    expect(paused, contains('href="/runs?background=1"'));
    expect((await fixture.get('/runs?background=1')), contains('href="/scheduling#dreaming"'));
    Future<Object?> runtimeStatus() async {
      final settings = jsonDecode(await fixture.get('/api/settings/runtime')) as Map;
      final jobs = (settings['jobs'] as List).cast<Map<String, Object?>>();
      return jobs.singleWhere((job) => job['name'] == dreamingJobId)['status'];
    }

    final statuses = [await runtimeStatus()];
    expect((await fixture.call('POST', '/scheduling/dreaming/resume')).statusCode, 200);
    expect(scheduler.isJobPaused(dreamingJobId), isFalse);
    expect(scheduler.nextFireFor(dreamingJobId), isNotNull);
    statuses.add(await runtimeStatus());
    expect(
      (await fixture.call('POST', '/api/scheduling/jobs/dreaming/toggle', body: {'status': 'active'})).statusCode,
      200,
    );
    expect((await fixture.call('POST', '/scheduling/dreaming/pause')).statusCode, 200);
    statuses.add(await runtimeStatus());
    expect(statuses, ['paused', 'active', 'paused']);
    expect(fixture.db.rows, hasLength(3));
    expect(await fixture.runtime.sessionService.listSessions(type: SessionType.cron), isEmpty);
  });

  test('counts only newly created reviews and settles reused evidence', () async {
    final fixture = await _Serve.open();
    final sessions = fixture.runtime.sessionService;
    final source = await sessions.createSession();
    final first = await fixture.exchange(source, 'Launch Thursday');
    final scheduler = fixture.scheduler;
    final daily = scheduler.jobsForTesting.singleWhere((entry) => entry.id == dreamingJobId);
    Map<String, dynamic> proposal(Message original, String decision) => {
      'findings': [
        {
          'kind': 'decision',
          'text': decision,
          'sources': [original.id],
        },
      ],
      'changes': [
        {
          'entry_id': null,
          'topic': 'launch-plans',
          'summary': decision,
          'after': decision,
          'reason': 'Confirmed in the conversation',
          'sources': [original.id],
        },
      ],
    };

    final request = fixture.call('POST', '/api/sessions/${source.id}/summary');
    final firstProposal = proposal(first, 'Launch Thursday');
    await fixture.wire.replyNext('launch decision', structured: firstProposal);
    final handoff = jsonDecode(await (await request).readAsString()) as Map;
    expect(handoff['status'], 'ready');
    final reviewId = (handoff['summary'] as Map)['review_id'];
    expect(reviewId, isA<String>());

    final reuse = scheduler.executeJobForTesting(daily);
    await fixture.wire.replyNext('launch decision', structured: firstProposal);
    await reuse;
    final record = await scheduler.latestFireFor(dreamingJobId);
    expect(record?.details?.calls, 1);
    expect(record?.details?.reviewed, 1);
    final artifact = (await sessions.readConversationArtifact(
      source.id,
      0,
      ConversationArtifact.conversationFindings,
    ))!;
    expect((artifact['reviews'] as Map).keys, [reviewId]);
    expect(artifact['cursors'], {'personal': 1});
    expect(record?.details?.proposals, 0);

    final second = await fixture.exchange(source, 'Book the venue');
    final create = scheduler.executeJobForTesting(daily);
    await fixture.wire.replyNext('venue decision', structured: proposal(second, 'Book the venue'));
    await create;
    final created = await scheduler.latestFireFor(dreamingJobId);
    expect(created?.details?.proposals, 1);
    expect(created?.details?.reviewed, 1);
  });

  test('moves past a full batch of refused channels without settling them', () async {
    final fixture = await _Serve.open();
    final sessions = fixture.runtime.sessionService;
    final refused = [
      for (var index = 0; index < const DreamingLimits().sessions; index++)
        await sessions.createSessionWithIdentity(
          id: '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
          type: SessionType.channel,
        ),
    ];
    final source = await sessions.createSessionWithIdentity(id: '00000000-0000-4000-8000-000000000100');
    final original = await fixture.exchange(source, 'Eligible for the next fire');
    final scheduler = fixture.scheduler;
    final daily = scheduler.jobsForTesting.singleWhere((entry) => entry.id == dreamingJobId);

    await scheduler.executeJobForTesting(daily);
    final first = await scheduler.latestFireFor(dreamingJobId);
    expect(first?.details?.outcome, PromptJobOutcome.refused);
    expect(first?.details?.calls, 0);

    final secondFire = scheduler.executeJobForTesting(daily);
    final reached = await Future.any([
      fixture.wire.waitForNextRequest().then((_) => true),
      secondFire.then((_) => false),
    ]);
    expect(reached, isTrue, reason: 'The next fire must reach the eligible source after the refused batch');
    final received = await fixture.wire.replyNext('no findings', structured: _empty);
    await secondFire;
    expect(received.text, contains(original.id));
    final second = await scheduler.latestFireFor(dreamingJobId);
    expect(second?.details?.calls, 1);
    expect(second?.details?.reviewed, 1);
    for (final session in refused) {
      expect(await sessions.readConversationArtifact(session.id, 0, ConversationArtifact.conversationFindings), isNull);
    }
  });

  test('resumes at the first conversation outside the call budget after restart', () async {
    final fixture = await _Serve.open();
    final sources = [
      for (var index = 0; index <= const DreamingLimits().calls; index++)
        await fixture.runtime.sessionService.createSessionWithIdentity(id: '00000000-0000-4000-8000-00000000010$index'),
    ];
    for (var day = 1; day <= 2; day++) {
      if (day > 1) await fixture.restart();
      for (final (index, source) in sources.indexed) {
        await fixture.exchange(source, 'Day $day source $index');
      }
      final scheduler = fixture.scheduler;
      final daily = scheduler.jobsForTesting.singleWhere((entry) => entry.id == dreamingJobId);
      final fire = scheduler.executeJobForTesting(daily);
      final inputs = <String>[];
      for (var call = 0; call < const DreamingLimits().calls; call++) {
        inputs.add((await fixture.wire.replyNext('empty findings', structured: _empty)).text);
      }
      await fire;
      expect((await scheduler.latestFireFor(dreamingJobId))?.details?.outcome, PromptJobOutcome.deferred);
      expect(inputs.first, contains(day == 1 ? 'Day 1 source 0' : 'Day 1 source 4'));
    }
  });

  test('enforces limits and reports outcomes without conversation content', () async {
    final fixture = await _Serve.open();
    final runtime = fixture.runtime;
    final sessions = runtime.sessionService;
    final findings = SessionFindings(
      sessions: sessions,
      messages: runtime.messageService,
      corpusFor: (_) => null,
      extract: (_, _, _, _, _) async => throw StateError('Expected the audited extraction boundary'),
    );
    final turns = TurnManager.fromCoordinator(
      coordinator: runtime.executions!,
      turnLimits: const TurnLimitsConfig.defaults(),
      sessions: sessions,
    );
    DreamingJob job(DreamingLimits limit) =>
        DreamingJob(sessions, findings, turns, (_, _) => null, runtime.kvService, limits: limit);
    final stopped = Completer<void>();
    final empty = await job(const DreamingLimits()).run(stopped.future);
    expect(empty.outcome, PromptJobOutcome.empty);
    expect(empty.calls, 0);
    final source = await sessions.createSession();
    final first = await fixture.exchange(source, 'private ORIGINAL_X1');
    for (final (label, limit) in <(String, DreamingLimits)>[
      ('zero sources', const DreamingLimits(sessions: 0)),
      ('zero calls', const DreamingLimits(calls: 0)),
      ('too little input', const DreamingLimits(inputBytes: 20)),
      ('zero output', const DreamingLimits(outputTokens: 0)),
      ('not enough for reservation', const DreamingLimits(spendCents: 44)),
      ('elapsed', const DreamingLimits(elapsed: Duration.zero)),
    ]) {
      final result = await job(limit).run(stopped.future);
      expect(result.outcome, PromptJobOutcome.deferred, reason: label);
      expect(result.calls, 0, reason: label);
      expect(await findings.scheduledPosition(source.id), 0);
      expect(fixture.wire.requests, isEmpty);
    }

    final work = job(const DreamingLimits(outputTokens: 8)).run(stopped.future);
    await fixture.wire.waitForNextRequest();
    final args = fixture.wire.arguments.last;
    expect(args[args.indexOf('--max-budget-usd') + 1], '0.03');
    expect(args[args.indexOf('--max-turns') + 1], '1');
    expect(args[args.indexOf('--model') + 1], dreamingClaudeModel);
    expect(fixture.evidenceEnvironments.last['CLAUDE_CODE_MAX_OUTPUT_TOKENS'], '8');
    await fixture.wire.replyNext('over budget', structured: _empty, outputTokens: 9);
    final failed = await work;
    expect(failed.outcome, PromptJobOutcome.refused);
    expect(failed.calls, 1);
    expect(await findings.scheduledPosition(source.id), 0);

    final expired = job(const DreamingLimits(elapsed: Duration(milliseconds: 350))).run(stopped.future);
    await fixture.wire.waitForNextRequest();
    final timeout = await expired;
    fixture.wire.drove++;
    expect(timeout.outcome, PromptJobOutcome.deferred);
    expect(timeout.calls, 1);
    expect(runtime.executions!.snapshot.providers['claude']?.active, 0);
    expect(await findings.scheduledPosition(source.id), 0);
    await fixture.waitForWorkers();

    final busy = await runtime.executions!.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.workflow,
        providerId: 'claude',
        retention: ConversationRetention.process,
        policy: ExecutionPolicy.host(),
        sessionId: 'foreground',
        isHumanInput: true,
      ),
    );
    expect(busy, isNotNull);
    final occupied = await job(const DreamingLimits()).run(stopped.future);
    expect(occupied.outcome, PromptJobOutcome.deferred);
    expect(occupied.calls, 0);
    await busy!.release();
    await fixture.waitForWorkers();

    final preempted = job(const DreamingLimits()).run(stopped.future);
    await fixture.wire.waitForNextRequest();
    final foreground = runtime.executions!.acquire(
      const ExecutionRequest(
        surface: ExecutionSurface.workflow,
        providerId: 'claude',
        retention: ConversationRetention.process,
        policy: ExecutionPolicy.host(),
        sessionId: 'foreground-same-lane',
        isHumanInput: true,
      ),
    );
    final yielded = await preempted.timeout(const Duration(seconds: 3));
    fixture.wire.drove++;
    expect(yielded.outcome, PromptJobOutcome.deferred);
    expect(yielded.calls, 1);
    expect(await findings.scheduledPosition(source.id), 0);
    final admitted = await foreground.timeout(const Duration(seconds: 4));
    expect(admitted, isNotNull);
    await admitted!.release();
    await fixture.waitForWorkers();

    final interrupted = job(const DreamingLimits()).run(stopped.future);
    await fixture.wire.waitForNextRequest();
    stopped.complete();
    final ended = await interrupted;
    fixture.wire.drove++;
    expect(ended.outcome, PromptJobOutcome.interrupted);
    expect(ended.calls, 1);
    expect(await findings.scheduledPosition(source.id), 0);
    await fixture.waitForWorkers();

    final scheduler = fixture.scheduler;
    final daily = scheduler.jobsForTesting.singleWhere((entry) => entry.id == dreamingJobId);
    final recovered = scheduler.executeJobForTesting(daily);
    final payload = {
      'findings': [
        {
          'kind': 'unresolved',
          'text': 'Private MODEL_X2',
          'sources': [first.id],
        },
      ],
      'changes': [],
    };
    await fixture.wire.waitForNextRequest();
    final (:process, :frame) = fixture.wire.requests[fixture.wire.drove++];
    expect(jsonEncode(frame), contains(first.id));
    process.emitStdout(
      jsonEncode({
        'type': 'result',
        'session_id': 'dreaming-native',
        'subtype': 'success',
        'is_error': false,
        'result': 'Private MODEL_X2',
        'structured_output': payload,
        'total_cost_usd': 0.0012,
        'modelUsage': {
          dreamingClaudeModel: {
            'inputTokens': 34,
            'outputTokens': 12,
            'cacheReadInputTokens': 10,
            'cacheCreationInputTokens': 5,
          },
        },
      }),
    );
    await recovered;
    expect(await findings.scheduledPosition(source.id), 1);
    final record = await scheduler.latestFireFor(dreamingJobId);
    expect(record?.details?.outcome, PromptJobOutcome.reviewed);
    expect(record?.details?.calls, 1);
    expect(record?.details?.reviewed, 1);
    expect(record?.details?.costUsd, 0.0012);
    expect(record?.details?.inputTokens, 34);
    expect(record?.details?.cacheReadTokens, 10);
    expect(record?.details?.cacheWriteTokens, 5);
    expect(record?.details?.outputTokens, 12);
    final second = await fixture.exchange(source, 'private NEXT_X3');
    final rerun = scheduler.executeJobForTesting(daily);
    final received = await fixture.wire.replyNext('no findings', structured: _empty);
    final newRows = (jsonDecode(received.text) as Map)['new_originals'] as List;
    expect(newRows.first['message_id'], second.id);
    expect(newRows.map((row) => row['position']).toSet(), {2});
    await rerun;
    expect(await findings.scheduledPosition(source.id), 2);
    final views = (await fixture.get('/scheduling')) + (await fixture.get('/runs?background=1'));
    expect(views, contains('No findings in reviewed exchanges'));
    expect(views, contains('Cost unavailable'));
    expect(views, contains('US\$0.0012'));
    expect(views, contains('34 input / 12 output tokens'));
    expect(views, contains('1 model call'));
    expect(
      fixture.db.rows.toString() + views,
      isNot(anyOf(contains('ORIGINAL_X1'), contains('MODEL_X2'), contains('NEXT_X3'))),
    );

    for (var position = 3; position <= 14; position++) {
      await fixture.exchange(source, 'exchange $position');
    }
    await runtime.messageService.insertMessage(
      sessionId: source.id,
      role: 'assistant',
      content: 'Unlinked answer',
      metadata: TurnCompletion.encode('missing request', 'unlinked turn', TurnStatus.completed, position: 15),
    );
    final deferredRequest = await fixture.exchange(source, 'exchange beyond the lookahead');
    final bounded = scheduler.executeJobForTesting(daily);
    await fixture.wire.replyNext('no findings', structured: _empty);
    await bounded;
    final deferred = await scheduler.latestFireFor(dreamingJobId);
    expect(deferred?.details?.outcome, PromptJobOutcome.deferred);
    expect(deferred?.details?.deferred, isNull);
    expect(deferred?.details?.reviewed, 12);
    expect(await findings.scheduledPosition(source.id), 14);

    final resumed = scheduler.executeJobForTesting(daily);
    final resumedEvidence = await fixture.wire.replyNext('no findings', structured: _empty);
    final resumedRows = (jsonDecode(resumedEvidence.text) as Map)['new_originals'] as List;
    expect(resumedRows.first['message_id'], deferredRequest.id);
    expect(resumedRows.map((row) => row['position']).toSet(), {16});
    await resumed;
    expect(await findings.scheduledPosition(source.id), 16);
  });
}

const _empty = <String, dynamic>{'findings': [], 'changes': []};

final class _Serve {
  new(this.root);
  final Directory root;
  late final config = File(p.join(root.path, 'dartclaw.yaml'));
  final db = _AuditRows();
  late DartclawRuntime runtime;
  late ContinuityClaudeWire wire;
  final evidenceEnvironments = <Map<String, String>>[];

  ScheduleService get scheduler => runtime.scheduleService!;

  static Future<_Serve> open({bool enabled = true}) async {
    final fixture = _Serve(await Directory.systemTemp.createTemp('dreaming-schedule-'));
    addTearDown(() => fixture.root.delete(recursive: true));
    await fixture.config.writeAsString('memory:\n  dreaming:\n    enabled: $enabled\n');
    await fixture.restart(initial: true);
    addTearDown(() async {
      await fixture.runtime.shutdown();
      resetTemplates();
    });
    return fixture;
  }

  Future<void> restart({bool initial = false}) async {
    if (!initial) await runtime.shutdown();
    wire = ContinuityClaudeWire(root);
    final fromDisk = DartclawConfig.load(configPath: config.path);
    final assets = await Isolate.resolvePackageUri(Uri.parse('package:dartclaw_runtime/dartclaw_runtime.dart'));
    final source = p.join(p.dirname(assets!.toFilePath()), 'src');
    initTemplates(p.join(source, 'templates'));
    final indices = <PostgresFtsTable, InMemoryFullTextIndex>{};
    runtime = await DartclawRuntime.build(
      DartclawConfig(
        memory: fromDisk.memory,
        gateway: const GatewayConfig(authMode: 'token', token: 'test-token'),
        credentials: const CredentialsConfig(entries: {'anthropic': CredentialEntry(apiKey: 'fixture-key')}),
        providers: ProvidersConfig(
          entries: {'claude': ProviderEntry(executable: Platform.resolvedExecutable, poolSize: 1)},
        ),
        server: ServerConfig(dataDir: root.path, claudeExecutable: Platform.resolvedExecutable),
      ),
      dataDir: root.path,
      port: 0,
      harnessFactory: HarnessFactory()
        ..register('claude', (config) {
          if (!config.environment.containsKey('CLAUDE_CODE_MAX_OUTPUT_TOKENS')) return FakeAgentHarness();
          evidenceEnvironments.add(config.environment);
          return wire.harness(allowedTools: const [], environment: config.environment, guards: config.guardChain);
        }),
      taskBackendFactory: (_) async => db,
      taskBackendIsPrepared: true,
      searchIndexFactory: (_, table, {required withinTransaction}) =>
          indices.putIfAbsent(table, InMemoryFullTextIndex.new),
      stderrLine: (_) {},
      exitFn: (_) => fail('Unexpected startup exit'),
      resolvedConfigPath: config.path,
      resolvedAssets: ResolvedAssets.fromSourceTree(
        templatesDir: p.join(source, 'templates'),
        staticDir: p.join(source, 'static'),
        source: AssetSource.sourceTreeDefault,
      ),
      messageRedactor: MessageRedactor(),
      runtimeCwd: root.path,
      runWorkflowSkillsBootstrap: false,
    );
    scheduler.start();
  }

  Future<void> waitForTerminal() => _wait(() => !scheduler.isJobRunning(dreamingJobId));
  Future<void> waitForWorkers() => _wait(() => runtime.executions!.snapshot.providers['claude']?.active == 0);

  Future<void> _wait(bool Function() satisfied) =>
      Stream<void>.periodic(const Duration(milliseconds: 4))
          .firstWhere((_) => satisfied())
          .timeout(const Duration(seconds: 5));

  Future<Message> exchange(Session session, String text) async {
    final request = await runtime.messageService.insertMessage(sessionId: session.id, role: 'user', content: text);
    await TurnCompletion.persistSuccess(
      runtime.messageService,
      sessionId: session.id,
      requestId: request.id,
      turnId: 'turn-${request.id}',
      answer: 'Noted.',
    );
    return request;
  }

  Future<String> get(String path) async {
    final response = await call('GET', path);
    expect(response.statusCode, 200, reason: path);
    return response.readAsString();
  }

  Future<Response> call(String method, String path, {bool authorized = true, Map<String, Object?>? body}) async =>
      runtime.server!.handler(
        Request(
          method,
          Uri.parse('http://localhost$path'),
          body: body == null ? null : jsonEncode(body),
          headers: {
            if (authorized) 'Authorization': 'Bearer test-token',
            if (body != null) 'Content-Type': 'application/json',
          },
        ),
      );
}

// The live database suite verifies the same repository on PostgreSQL. This boundary fixture
// records the rows needed for in-process HTTP timing and keeps database state across serve restart.
final class _AuditRows implements DatabaseBackend {
  final rows = <String, Map<String, Object?>>{};
  static const _columns = [
    'id',
    'job_id',
    'started_at',
    'ended_at',
    'status',
    'session_id',
    'error',
    'input_tokens',
    'output_tokens',
    'cache_read_tokens',
    'cache_write_tokens',
    'details',
  ];

  @override
  Future<int> execute(String sql, [List<Object?> args = const []]) async {
    if (sql.startsWith('INSERT INTO prompt_job_runs')) {
      rows[args.first as String] = Map.fromIterables(_columns, args);
    } else if (sql.contains('UPDATE prompt_job_runs') && sql.contains('WHERE id')) {
      final row = rows[args[9]]!;
      if (row['status'] != args[10]) return 0;
      row.addAll(Map.fromIterables(_columns.skip(3), args.take(9)));
    } else if (sql.startsWith('UPDATE prompt_job_runs')) {
      final running = rows.values.where((row) => row['status'] == args[2]);
      for (final row in running.toList()) {
        row['status'] = args[0];
        row['error'] = args[1];
      }
    }
    return 1;
  }

  @override
  Future<List<Map<String, Object?>>> query(String sql, [List<Object?> args = const []]) async {
    if (sql.trim() == 'SELECT 1') return [{}];
    if (sql.contains('COUNT(*)')) {
      return [
        {'cnt': sql.contains('prompt_job_runs') ? rows.length : 0},
      ];
    }
    if (!sql.contains('prompt_job_runs')) return const [];
    final selected = rows.values.toList().reversed;
    if (sql.contains('job_id = ?')) {
      return selected.where((row) => row['job_id'] == args.first).take(args[1] as int).toList();
    }
    return selected.toList();
  }

  @override
  Future<void> close() async {}

  @override
  Future<DatabaseStatement> prepare(String sql) async => (await openPreparedTaskBackend()).prepare(sql);

  @override
  Future<T> transaction<T>(Future<T> Function(DatabaseBackend) body) => body(this);
}
