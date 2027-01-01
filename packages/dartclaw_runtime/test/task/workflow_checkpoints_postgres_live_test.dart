@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_workflow/src/workflow/workflow_git_lifecycle.dart' show runDeterministicPublish;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowContext,
        WorkflowTurnAdapter,
        DatabaseWorkflowRunRepository,
        MergeResolveConfig,
        OutputConfig,
        OnErrorPolicy,
        WorkflowDefinition,
        WorkflowEffect,
        WorkflowEffects,
        WorkflowGitPromotionConflict,
        WorkflowGitPromotionResult,
        WorkflowGitPromotionSuccess,
        WorkflowGitPublishResult,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        WorkflowLoop,
        WorkflowPersistencePorts,
        WorkflowPublishStatus,
        WorkflowRun,
        WorkflowService,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowWorktreeBinding;

import 'package:path/path.dart' as p;

import 'package:test/test.dart';

import '../integration/team_conversations_fixture.dart';

Future<TeamServe> _serve(
  TestPostgresInstallation fixture, {
  bool initialize = false,
  String? dsn,
  Directory? root,
}) async {
  return _serveWithOwner(
    fixture,
    await fixture.open(initialize: initialize, dsn: dsn, dataDir: root),
    root: root,
  );
}

Future<TeamServe> _serveWithOwner(TestPostgresInstallation fixture, PostgresBackend owner, {Directory? root}) async {
  final app = TeamServe(root ?? fixture.root);
  addTearDown(app.close);
  await app.restart(dreaming: false, backend: owner);
  return app;
}

Future<void> _git(String cwd, List<String> args) async {
  final result = await Process.run('git', args, workingDirectory: cwd);
  expect(result.exitCode, 0, reason: result.stderr.toString());
}

WorkflowRun _run(String id, {WorkflowRunStatus status = WorkflowRunStatus.running, DateTime? at}) {
  final now = at ?? DateTime.now();
  return WorkflowRun(id: id, definitionName: 'decision-check', startedAt: now, updatedAt: now, status: status);
}

void main() {
  test('pages run summaries without payloads', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final owner = await fixture.open(initialize: true);
    final app = await _serveWithOwner(fixture, owner);
    final time = DateTime.utc(2025, 9, 10);
    final body = 'synthetic' * 12000;
    final runs = DatabaseWorkflowRunRepository(owner);
    for (final id in ['b', 'c', 'e', 'd', 'a']) {
      await runs.insert(
        _run(id, at: time).copyWith(
          tokenUsageComplete: id != 'a',
          definitionJson: {
            'name': 'decision-check',
            'steps': [
              {'prompt': body},
            ],
          },
          contextJson: {
            'data': {'secret': body},
          },
          variablesJson: {'PROJECT': 'stable'},
        ),
      );
    }
    final changed = (await runs.getById('b'))!.copyWith(totalTokens: 17, tokenUsageComplete: false);
    expect(await runs.update(changed), isTrue);
    final binding = WorkflowWorktreeBinding(key: 'b', path: fixture.root.path, branch: 'head', workflowRunId: 'b');
    await app.runs.setWorktreeBinding('b', binding);
    final seen = <String>[];
    final views = <List<Map<String, Object?>>>[];
    final probe = DatabaseWorkflowRunRepository(RecordingDatabaseBackend(owner, onRows: views.add));
    for (final offset in [0, 2, 4]) {
      final rows = await probe.summaries(limit: 2, offset: offset);
      final page = await app.runtime.workflowService.summaries(limit: 2, offset: offset);
      expect(page, rows);
      seen.addAll(page.map((r) => r.id));
      for (final row in page) {
        expect(row.stepCount, 1);
        expect(row.projectId, 'stable');
        expect(row.totalTokens, row.id == 'b' ? 17 : 0);
        expect(row.tokenUsageComplete, row.id != 'a' && row.id != 'b');
      }
    }
    expect(seen, ['e', 'd', 'c', 'b', 'a']);
    expect(views.map((v) => v.length), [2, 2, 1]);
    for (final rows in views) {
      expect(
        rows.first.keys,
        unorderedEquals([
          'id',
          'definition_name',
          'status',
          'started_at',
          'updated_at',
          'completed_at',
          'total_tokens',
          'token_usage_complete',
          'current_step_index',
          'origin_json',
          'summary_project',
          'approval_step',
          'step_count',
        ]),
      );
      expect(utf8.encode(jsonEncode(rows)).length, lessThan(1200));
    }
    await app.close();
    final restored = await _serve(fixture);
    expect(
      await File(p.join(customWorkflowsDir(fixture.root.path), 'decision-check.yaml')).readAsString(),
      contains('name: decision-check'),
    );
    final run = (await restored.runtime.workflowService.get('b'))!;
    expect(run.definitionName, 'decision-check');
    expect(run.definitionJson['name'], 'decision-check');
    expect(run.definitionJson['steps'][0]['prompt'], body);
    expect(run.contextJson['data']['secret'], body);
    expect(run.totalTokens, 17);
    expect(run.tokenUsageComplete, isFalse);
    expect(run.workflowWorktrees.single.toJson(), binding.toJson());
    expect((await restored.runtime.workflowService.summaries(limit: 1, offset: 3)).single.id, 'b');
  });

  test('bounds cancel and shutdown task reads by run', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final owner = await fixture.open(initialize: true);
    final repo = DatabaseWorkflowRunRepository(owner);
    final reads = <List<Map<String, Object?>>>[];
    final tasks = TaskService(
      DatabaseTaskRepository(RecordingDatabaseBackend(owner, onRows: reads.add)),
      agentExecutionRepository: DatabaseAgentExecutionRepository(owner),
    );
    final bus = EventBus();
    final messages = MessageService(baseDir: fixture.root.path);
    final kv = KvService.postgres(owner);
    addTearDown(messages.dispose);
    addTearDown(bus.dispose);
    addTearDown(kv.dispose);
    await repo.insert(_run('idle', status: WorkflowRunStatus.paused));
    Future<void> child(String id, String runId) async {
      await tasks.create(id: id, title: 'child', description: 'owned', workflowRunId: runId, autoStart: true);
    }

    await child('inactive', 'idle');
    Future<(int, int)> measure(int size) async {
      await owner.execute(
        """INSERT INTO tasks(id,title,description,type,status,created_at,workflow_run_id)
       SELECT 'history-'||n,'unrelated',repeat('x',4096),'agent','queued','2025-01-01','idle'
       FROM generate_series(1,?::int) AS n ON CONFLICT DO NOTHING""",
        [size],
      );
      await owner.execute('ANALYZE tasks');
      final first = 'cancel-$size', second = 'dispose-$size';
      await repo.insert(_run(first));
      await repo.insert(_run(second));
      await child('a-$size', first);
      await child('b-$size', second);
      await child('c-$size', first);
      await tasks.transition('c-$size', TaskStatus.cancelled);
      final service = WorkflowService.lifecycleOnly(
        repository: repo,
        taskService: tasks,
        messageService: messages,
        eventBus: bus,
        kvService: kv,
        dataDir: fixture.root.path,
        debugSeedActiveExecutors: {second: Future.value()},
      );
      reads.clear();
      await service.cancel(first);
      expect((await tasks.get('a-$size'))!.status, TaskStatus.cancelled);
      expect((await tasks.get('b-$size'))!.status, TaskStatus.queued);
      expect((await tasks.get('c-$size'))!.status, TaskStatus.cancelled);
      await service.dispose();
      expect((await tasks.get('b-$size'))!.status, TaskStatus.cancelled);
      expect((await tasks.get('inactive'))!.status, TaskStatus.queued);
      final rows = reads.expand((batch) => batch).where((row) => row.containsKey('task_workflow_run_id')).toList();
      expect(rows.map((r) => r['task_workflow_run_id']), [first, first, second]);
      final explain = await owner.query(
        'EXPLAIN (ANALYZE, COSTS OFF) SELECT * FROM tasks WHERE workflow_run_id IN (?)',
        [first],
      );
      expect(explain.toString(), contains('idx_tasks_workflow_run_id'));
      expect(explain.toString(), contains('rows=2'));
      return (rows.length, utf8.encode(jsonEncode(rows)).length);
    }

    final small = await measure(1000);
    final large = await measure(10000);
    expect(large.$1, small.$1);
    expect(large.$2, lessThan(small.$2 + 128));
  });

  test('reconciles workflow effects at ownership cuts', () async {
    for (final boundary in ['intent', 'claim', 'send', 'receipt']) {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final db = await fixture.observe();
      final proxy = await PostgresWireCut.listen(
        boundary == 'intent' ? PostgresCut.commitRequest : PostgresCut.commitReply,
      );
      addTearDown(proxy.close);
      final received = Completer<void>();
      final validating = Completer<void>();
      final reconcileNow = Completer<void>();
      final quarantined = Completer<void>();
      final unblock = Completer<void>();
      addTearDown(() {
        if (!reconcileNow.isCompleted) reconcileNow.complete();
        if (!unblock.isCompleted) unblock.complete();
      });
      late final PostgresInterlock writer;
      final owner =
          await InstallationOpener(
            writerFactory: (recover) => writer = PostgresInterlock(
              reconcile: (candidate) async {
                if (!proxy.intercepted.isCompleted && !received.isCompleted) return recover(candidate);
                if (!validating.isCompleted) validating.complete();
                await reconcileNow.future;
                await recover(candidate);
                expect(writer.isReady, isFalse);
                if (!quarantined.isCompleted) quarantined.complete();
                await unblock.future;
              },
            ),
          )(
            DartclawConfig(
              server: ServerConfig(dataDir: fixture.root.path),
              database: DatabaseConfig(url: Uri.parse(fixture.dsn).replace(port: proxy.port).toString()),
            ),
            initialize: true,
          );
      addTearDown(owner.close);
      final repo = DatabaseWorkflowRunRepository(owner);
      final effects = repo.effects;
      final run = _run('original');
      await repo.insert(run);
      await repo.insert(_run('other'));
      final calls = <String>[];

      final finish = Completer<void>();
      addTearDown(() {
        if (!finish.isCompleted) finish.complete();
      });
      Future<Map<String, dynamic>> send(String id) async {
        final claim = (await db.query('SELECT run_id,state,target FROM workflow_effects WHERE id=?', [id])).single;
        expect(claim['state'], 'claimed');
        expect(claim['target'], hasLength(64));
        expect(claim['run_id'], run.id);
        calls.add(id);
        if (boundary == 'send') {
          received.complete();
          await finish.future;
        }
        return {'commit': 'HEAD'};
      }

      Future<Map<String, dynamic>> dispatch() =>
          effects.dispatch(run.id, 'promote:step:original', ['project', 'branch', 'original'], send);
      if (boundary != 'send') {
        proxy.armAfter = boundary == 'receipt'
            ? "UPDATE workflow_effects SET state='confirmed'"
            : "UPDATE workflow_effects SET state='claimed'";
      }
      final pending = expectLater(dispatch(), throwsA(isA<StorageException>()));
      await (boundary == 'send' ? received.future : proxy.intercepted.future).timeout(const Duration(seconds: 10));
      proxy.disconnect();
      await validating.future.timeout(const Duration(seconds: 10));
      final before = (await db.query('SELECT state FROM workflow_effects')).single;
      final wasSent = ['receipt', 'send'].contains(boundary);
      expect(before['state'], switch (boundary) {
        'intent' => 'ready',
        'receipt' => 'confirmed',
        _ => 'claimed',
      });
      expect(writer.isReady, isFalse);
      await expectLater(Future.sync(dispatch), throwsA(isA<StorageException>()));
      expect(calls, hasLength(wasSent ? 1 : 0));
      reconcileNow.complete();
      await quarantined.future.timeout(const Duration(seconds: 10));
      final row = (await db.query('SELECT id,state FROM workflow_effects')).single;
      final id = row['id'] as String;
      final state = switch (boundary) {
        'intent' => 'ready',
        'receipt' => 'confirmed',
        _ => 'uncertain',
      };
      expect(row['state'], state);
      final sent = wasSent ? [id] : <String>[];
      expect(calls, sent);
      await expectLater(Future.sync(dispatch), throwsA(isA<StorageException>()));
      expect(calls, sent);
      unblock.complete();
      await awaitTeamState(() async => writer.isReady ? true : null, 'ready after ownership confirmation');
      expect(calls, sent);
      if (boundary == 'send') finish.complete();
      await pending;
      if (state == 'uncertain') {
        await expectLater(dispatch(), throwsStateError);
        await expectLater(effects.requireSettled(run.id), throwsStateError);
        final app = TeamServe(fixture.root);
        addTearDown(app.close);
        await app.restart(dreaming: false, backend: owner);
        final control = app.runtime.workflowService;
        await control.recoverIncompleteRuns();
        final blocked = (await control.get(run.id))!;
        expect(blocked.status, WorkflowRunStatus.paused);
        expect(blocked.errorMessage, contains(id));
        await expectLater(control.resume(run.id), throwsStateError);
        await expectLater(control.cancel(run.id), throwsStateError);
        await owner.execute("UPDATE workflow_runs SET status='failed' WHERE id=?", [run.id]);
        await expectLater(control.retry(run.id), throwsStateError);
        await effects.dispatch('other', 'initialize', ['different'], (id) async => {'branch': id});
        expect((await effects.inspect(id))!.state, 'uncertain');
      } else {
        expect(await dispatch(), {'commit': 'HEAD'});
        expect(await dispatch(), {'commit': 'HEAD'});
        expect((await effects.inspect(id))!.state, 'confirmed');
      }
      expect(calls, state == 'ready' ? [id] : sent);
    }
  });

  test('settles only matching workflow effect evidence', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final backend = await fixture.open(initialize: true);
    final runs = DatabaseWorkflowRunRepository(backend);
    final owner = runs.effects;
    final db = await fixture.observe();
    final calls = <String>[];
    final ids = <String>[];
    for (final name in ['confirmed', 'absent']) {
      await runs.insert(_run(name));
      await expectLater(
        owner.dispatch(name, 'publish:null', ['repo', 'branch', null, null, null, null, false, null], (id) async {
          ids.add(id);
          if (name == 'confirmed') calls.add(id);
          throw StateError('lost reply');
        }),
        throwsStateError,
      );
    }
    await db.execute("UPDATE workflow_runs SET context_json='{\"candidate\":\"newer\"}'");
    final expected = (await owner.inspect(ids.first))!;
    final candidate = await InstallationOpener().inspect(
      DartclawConfig(
        server: ServerConfig(dataDir: fixture.root.path),
        database: DatabaseConfig(url: fixture.dsn),
      ),
      (reader) => WorkflowEffects(reader).inspect(ids.first),
    );
    expect(candidate, expected);
    await backend.close();
    final writer = await fixture.open();
    final offline = WorkflowEffects(writer);
    const outcome = {
      'status': 'success',
      'branch': 'branch',
      'remote': 'origin',
      'prUrl': '',
      'heldPaths': <String>[],
      'warnings': <String>[],
    };
    for (final proof in [
      offline.resolve(expected, operationId: ids.last, target: expected.target, receipt: 'wrong id', result: outcome),
      offline.resolve(expected, operationId: expected.id, target: 'later', receipt: 'wrong target', result: outcome),
      offline.resolve(expected, operationId: expected.id, target: expected.target, receipt: 'maybe'),
      offline.resolve(
        expected,
        operationId: expected.id,
        target: expected.target,
        receipt: 'stale',
        excludedLateCompletion: true,
        result: outcome,
      ),
    ]) {
      await expectLater(proof, throwsStateError);
    }
    expect(await offline.inspect(expected.id), expected);
    for (final invalid in [
      {'commit': 'settled'},
      {...outcome, 'status': 'unrecognized'},
      {
        ...outcome,
        'heldPaths': ['valid', 42],
      },
      {...outcome, 'status': 'held'},
      {...outcome, 'warnings': null},
    ]) {
      await expectLater(
        offline.resolve(
          expected,
          operationId: expected.id,
          target: expected.target,
          receipt: 'receiver:1',
          result: invalid,
        ),
        throwsStateError,
      );
      expect(await offline.inspect(expected.id), expected);
      await expectLater(offline.requireSettled(expected.runId), throwsStateError);
    }
    Future<WorkflowEffect> confirm() => offline.resolve(
      expected,
      operationId: expected.id,
      target: expected.target,
      receipt: 'receiver:1',
      result: outcome,
    );
    final saved = await confirm();
    expect(saved.state, 'confirmed');
    expect(await confirm(), saved);
    await expectLater(
      offline.resolve(
        expected,
        operationId: expected.id,
        target: expected.target,
        receipt: 'receiver:1',
        result: {'commit': 'other'},
      ),
      throwsStateError,
    );
    final absent = (await offline.inspect(ids.last))!;
    Future<WorkflowEffect> clear() => offline.resolve(
      absent,
      operationId: absent.id,
      target: absent.target,
      receipt: 'terminated before delivery',
      excludedLateCompletion: true,
    );
    final available = await clear();
    expect(available.state, 'ready');
    expect(await clear(), available);
    await expectLater(offline.requireSettled('absent', recovering: true), throwsStateError);
    expect(await offline.hold(available), isTrue);
    expect(await offline.hold(available), isFalse);
    await expectLater(offline.requireSettled('absent'), throwsStateError);
    final restored = (await offline.inspect(available.id))!;
    await offline.resolve(
      restored,
      operationId: restored.id,
      target: restored.target,
      receipt: 'receiver history checked through restore',
      excludedLateCompletion: true,
    );
    expect(calls, [expected.id]);
    for (final name in ['confirmed', 'absent']) {
      await offline.requireSettled(name);
      expect((await DatabaseWorkflowRunRepository(db).getById(name))!.contextJson, {'candidate': 'newer'});
    }
    await expectLater(
      offline.dispatch('confirmed', 'publish:null', ['repo', 'branch', 'newer'], (id) async => fail('wrong candidate')),
      throwsStateError,
    );
    final session = DatabaseWorkflowRunRepository(writer);
    final run = (await session.getById('confirmed'))!;
    final context = WorkflowContext(variables: const {'PROJECT': 'repo', 'BRANCH': 'branch'});
    var redispatches = 0;
    final error = await runDeterministicPublish(
      run: run,
      definition: WorkflowDefinition(name: 'publish-test', description: 'publish', steps: const []),
      context: context,
      branch: 'branch',
      turnAdapter: WorkflowTurnAdapter(
        reserveTurn: (_) async => fail('unexpected turn'),
        executeTurn: (_, _, _, {required source}) => fail('unexpected execution'),
        waitForOutcome: (_, _) async => fail('unexpected wait'),
        publishWorkflowBranch:
            ({
              required runId,
              required projectId,
              required branch,
              required pullRequestBase,
              required pushOnly,
              pullRequest,
            }) async {
              redispatches++;
              fail('duplicate publish');
            },
      ),
      repository: session,
      persistContext: (_, _) async {},
      workflowProjectId: (_, _) => 'repo',
    );
    expect(redispatches, 0);
    expect(error, isNull);
    expect(context['publish.status'], 'success');
    expect(context['publish.branch'], 'branch');
    expect(
      await offline.dispatch('absent', 'publish:null', ['repo', 'branch', null, null, null, null, false, null], (
        id,
      ) async {
        calls.add(id);
        return outcome;
      }),
      outcome,
    );
    expect(calls, ids);
  });
  test('each executor rejects foreign evidence and replays its own output', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    addTearDown(db.close);
    final runs = DatabaseWorkflowRunRepository(db);
    final owner = runs.effects;
    final run = _run('shapes');
    await runs.insert(run);
    const cases = <String, Map<String, dynamic>>{
      'initialize': {'branch': 'feature'},
      'land': {'keptReason': null},
      'promote:step:original': {'commit': 'HEAD'},
      'commit:task': {
        'sha': 'abc',
        'staged': ['file'],
      },
      'commit:skipped': {},
      'capture:_merge_resolve.step.0:0': {'sha': null, 'dirty': false, 'error': null},
      'cleanup:_merge_resolve.step.0:retry': {'error': null},
      'cleanup:completed': {},
      'bash:build:test:{"map.index":1}': {
        'success': true,
        'outputs': {
          'build:test.status': 'success',
          'build:test.exitCode': 0,
          'build:test.tokenCount': 0,
          'build:test.workdir': '/repo',
        },
      },
      'bash:build:{x}:{}': {
        'success': true,
        'outputs': {
          'build:{x}.status': 'success',
          'build:{x}.exitCode': 0,
          'build:{x}.tokenCount': 0,
          'build:{x}.workdir': '/repo',
        },
      },
      'bash:step:{}': {
        'success': false,
        'outputs': {'step.status': 'failed', 'step.exitCode': 1, 'step.tokenCount': 0, 'step.error': 'failed'},
        'error': 'failed',
      },
    };
    for (final entry in cases.entries) {
      final slot = entry.key;
      if (slot.contains('build:{x}')) {
        await runs.insert(_run('live-shell'));
        expect(await owner.dispatch('live-shell', slot, [slot], (_) async => entry.value), entry.value);
        expect(await owner.dispatch('live-shell', slot, [slot], (_) async => fail('repeated shell step')), entry.value);
      }
      late String operation;
      await expectLater(
        owner.dispatch(run.id, slot, [slot], (id) async {
          operation = id;
          throw StateError('lost reply');
        }),
        throwsStateError,
      );
      final held = (await owner.inspect(operation))!;
      Future<WorkflowEffect> confirm(Map<String, dynamic> result) =>
          owner.resolve(held, operationId: operation, target: held.target, receipt: 'receiver', result: result);
      await expectLater(confirm({'status': 'unrelated'}), throwsStateError, reason: slot);
      if (slot.startsWith('bash:')) {
        await expectLater(
          confirm({
            ...entry.value,
            'outputs': {...entry.value['outputs'] as Map<String, dynamic>, 'step_outcome': 'injected'},
          }),
          throwsStateError,
        );
      }
      expect(await owner.inspect(operation), held);
      await confirm(entry.value);
      expect(await owner.dispatch(run.id, slot, [slot], (_) async => fail('repeated $slot')), entry.value);
    }
    await owner.requireSettled(run.id);
  });

  test('a shell confirmation needs every output the saved definition declares', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    addTearDown(db.close);
    final runs = DatabaseWorkflowRunRepository(db);
    final owner = runs.effects;
    const definition = WorkflowDefinition(
      name: 'release',
      description: 'Read the version',
      steps: [
        WorkflowStep(
          id: 'read',
          name: 'Read',
          taskType: WorkflowTaskType.bash,
          prompts: ['cat VERSION'],
          outputs: {'version': OutputConfig()},
        ),
      ],
    );
    final run = _run('declared').copyWith(definitionJson: definition.toJson());
    await runs.insert(run);
    Future<WorkflowEffect> lost(String slot) async {
      late String operation;
      await expectLater(
        owner.dispatch(run.id, slot, [slot], (id) async {
          operation = id;
          throw StateError('lost reply');
        }),
        throwsStateError,
      );
      return (await owner.inspect(operation))!;
    }

    Future<WorkflowEffect> confirm(WorkflowEffect held, Map<String, dynamic> result) =>
        owner.resolve(held, operationId: held.id, target: held.target, receipt: 'receiver', result: result);
    const metadata = {'read.status': 'success', 'read.exitCode': 0, 'read.tokenCount': 0, 'read.workdir': '/repo'};
    final complete = {
      'success': true,
      'outputs': {...metadata, 'version': '0.33.0'},
    };
    final held = await lost('bash:read:{}');
    await expectLater(
      confirm(held, {'success': true, 'outputs': metadata}),
      throwsA(isA<StateError>().having((e) => e.message, 'message', contains('version'))),
    );
    expect(await owner.inspect(held.id), held);
    await confirm(held, complete);
    expect(await owner.dispatch(run.id, 'bash:read:{}', ['bash:read:{}'], (_) async => fail('repeated')), complete);

    const failure = {
      'success': false,
      'outputs': {'read.status': 'failed', 'read.exitCode': 1, 'read.tokenCount': 0, 'read.error': 'failed'},
      'error': 'failed',
    };
    final failed = await lost('bash:read:{"map.index":1}');
    expect((await confirm(failed, failure)).state, 'confirmed', reason: 'a failed step has no declared outputs');
  });

  test('an unreadable prior confirmation requires corrected output for the original receipt', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    final runs = DatabaseWorkflowRunRepository(db);
    final owner = runs.effects;
    final run = _run('repair');
    await runs.insert(run);
    final observed = await fixture.observe();
    await observed.execute(
      """INSERT INTO workflow_effects(id,run_id,slot,target,state,revision,receipt,result)
         VALUES ('prior',?,'initialize',?,'confirmed',4,'original','{"commit":"wrong"}')""",
      [
        run.id,
        sha256.convert(utf8.encode(jsonEncode(['project', 'main', false]))).toString(),
      ],
    );
    await owner.reconcile();
    await expectLater(owner.requireSettled(run.id), throwsStateError);
    final pending = (await owner.inspect('prior'))!;
    expect(pending.state, 'uncertain');
    expect(pending.receipt, 'original');
    await expectLater(owner.requireSettled(run.id), throwsStateError);
    await db.close();
    final writer = await fixture.open();
    addTearDown(writer.close);
    final offline = WorkflowEffects(writer);
    Future<WorkflowEffect> settle(String receipt, Map<String, dynamic>? result) => offline.resolve(
      pending,
      operationId: pending.id,
      target: pending.target,
      receipt: receipt,
      result: result,
      excludedLateCompletion: result == null,
    );
    const answer = {'branch': 'feature/repaired'};
    await expectLater(settle('replacement', answer), throwsStateError);
    await expectLater(settle('original', null), throwsStateError);
    await expectLater(settle('original', {'commit': 'wrong'}), throwsStateError);
    expect(await offline.inspect('prior'), pending);
    final confirmed = await settle('original', answer);
    expect(await settle('original', answer), confirmed);
    expect(confirmed.revision, pending.revision + 1);
    await offline.requireSettled(run.id);
    expect(
      await offline.dispatch(run.id, 'initialize', ['project', 'main', false], (_) async => fail('replayed')),
      answer,
    );
  });

  setUpAll(initEmbeddedTemplates);
  tearDownAll(resetTemplates);
  for (final onError in [OnErrorPolicy.pause, OnErrorPolicy.fail]) {
    test(
      'runs a failed shell step again after an explicit ${onError == OnErrorPolicy.pause ? 'resume' : 'retry'}',
      () async {
        final fixture = await TestPostgresInstallation.create(addTearDown);
        final app = await _serve(fixture, initialize: true);
        final service = app.runtime.workflowService;
        final definition = WorkflowDefinition(
          name: 'needs-file',
          description: 'Waits for an operator',
          steps: [
            WorkflowStep(
              id: 'check',
              name: 'Check',
              taskType: WorkflowTaskType.bash,
              prompts: const [r'echo "$DARTCLAW_WORKFLOW_OPERATION_ID" >> received; test -f ready'],
              onError: onError,
            ),
          ],
        );
        final now = DateTime.now();
        const id = 'operator-fix';
        await app.runs.insert(
          WorkflowRun(
            id: id,
            definitionName: definition.name,
            definitionJson: definition.toJson(),
            startedAt: now,
            updatedAt: now,
            status: WorkflowRunStatus.running,
            origin: const RunOrigin(surface: 'api'),
          ),
        );
        await service.recoverIncompleteRuns();
        await _wait(app, id, onError == OnErrorPolicy.pause ? WorkflowRunStatus.paused : WorkflowRunStatus.failed);
        final workspace = p.join(fixture.root.path, 'workspace');
        await File(p.join(workspace, 'ready')).writeAsString('');
        await (onError == OnErrorPolicy.pause ? service.resume(id) : service.retry(id));
        await _wait(app, id, WorkflowRunStatus.completed);
        final operations = await File(p.join(workspace, 'received')).readAsLines();
        expect(operations.toSet(), hasLength(2));
        await app.close();
      },
    );
  }

  for (final failing in ['publish', 'promotion']) {
    test('a retry sends a failed $failing again, and recovery replays the recorded failure', () async {
      final fixture = await TestPostgresInstallation.create(addTearDown);
      final db = await fixture.open(initialize: true);
      addTearDown(db.close);
      final runs = DatabaseWorkflowRunRepository(db);
      var fixed = false;
      var sends = 0;
      WorkflowService service() => _gitService(
        db,
        fixture.root,
        publish: () {
          if (failing == 'publish') sends++;
          return WorkflowGitPublishResult(
            status: fixed || failing != 'publish' ? WorkflowPublishStatus.success : WorkflowPublishStatus.failed,
            branch: 'integration',
            remote: 'origin',
            prUrl: '',
            error: fixed || failing != 'publish' ? null : 'token expired',
          );
        },
        promote: () {
          if (failing == 'promotion') sends++;
          return fixed || failing != 'promotion'
              ? const WorkflowGitPromotionSuccess(commitSha: 'abc')
              : const WorkflowGitPromotionConflict(conflictingFiles: ['file'], details: 'both changed file');
        },
      );
      final run = _itemRun('deliver', _deliveryDefinition);
      await runs.insert(run);
      await _recover(service(), run.id, WorkflowRunStatus.failed);
      expect(sends, 1);

      fixed = true;
      await db.execute("UPDATE workflow_runs SET status='running' WHERE id=?", [run.id]);
      final recovered = await _recover(service(), run.id, WorkflowRunStatus.failed);
      expect(recovered.errorMessage, contains(failing));
      expect(sends, 1, reason: 'a server stop does not authorize a second send');

      final retried = service();
      await retried.retry(run.id);
      final done = await _settled(retried, run.id, WorkflowRunStatus.completed);
      expect(sends, 2);
      expect((done.contextJson['data'] as Map)['publish.status'], 'success');
      final gate = await File(p.join(fixture.root.path, 'workspace', 'gate')).readAsLines();
      expect(gate, hasLength(failing == 'publish' ? 1 : 3), reason: 'every new pass of a conflicted item starts over');
    });
  }

  test('a retry reopens only failed effects', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    addTearDown(db.close);
    final runs = DatabaseWorkflowRunRepository(db);
    final effects = runs.effects;
    Map<String, dynamic> publish(String status, {String? held}) => {
      'status': status,
      'branch': 'integration',
      'remote': 'origin',
      'prUrl': '',
      'heldPaths': [if (held != null) '.claude/settings.json'],
      'heldCandidate': held,
      'warnings': const <String>[],
    };
    final kept = {
      'land': {'keptReason': 'busy'},
      'publish:success': publish('success'),
      'publish:unchanged': publish('unchanged'),
      'publish:held': publish('held', held: 'tree'),
      'promote:success': {'commit': 'abc'},
      'promote:held': {
        'paths': ['.claude/settings.json'],
        'candidate': 'tree',
      },
      'initialize': {'branch': 'integration'},
      'capture:_merge_resolve.step.0:0': {'sha': 'abc', 'dirty': false, 'error': 'busy'},
    };
    final reopened = {
      'publish:failed': publish('failed'),
      'promote:conflict': {
        'files': ['file'],
        'details': 'both changed file',
      },
      'promote:error': {'error': 'target branch is locked'},
    };
    await runs.insert(_run('shapes'));
    await runs.insert(_run('other'));
    for (final id in ['shapes', 'other']) {
      for (final MapEntry(key: slot, value: result) in {...kept, ...reopened}.entries) {
        await effects.dispatch(id, slot, [slot], (_) async => result);
      }
    }
    await effects.reopenFailures('shapes');
    Future<Set<Object?>> slots(String id) async => {
      for (final row in await db.query('SELECT slot FROM workflow_effects WHERE run_id=?', [id])) row['slot'],
    };
    expect(await slots('shapes'), kept.keys.toSet());
    expect(await slots('other'), {...kept.keys, ...reopened.keys});
  });

  for (final converges in [true, false]) {
    test(
      'the serial pass promotes a conflicted item once more and then ${converges ? 'completes' : 'fails'}',
      () async {
        final fixture = await TestPostgresInstallation.create(addTearDown);
        final db = await fixture.open(initialize: true);
        addTearDown(db.close);
        final runs = DatabaseWorkflowRunRepository(db);
        final definition = WorkflowDefinition(
          name: _deliveryDefinition.name,
          description: _deliveryDefinition.description,
          project: _deliveryDefinition.project,
          gitStrategy: const WorkflowGitStrategy(
            worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perMapItem),
            mergeResolve: MergeResolveConfig(enabled: true),
          ),
          steps: _deliveryDefinition.steps,
        );
        final created = _itemRun('serial', definition);
        final run = created.copyWith(
          contextJson: {
            ...created.contextJson,
            'data': {
              ...created.contextJson['data'] as Map<String, dynamic>,
              '_merge_resolve.items-map.0.attempt_counter': const MergeResolveConfig().maxAttempts,
            },
          },
        );
        await runs.insert(run);
        var sends = 0;
        late WorkflowRun checkpoint;
        WorkflowService service() => _gitService(
          db,
          fixture.root,
          promote: () async {
            if (++sends == 2) checkpoint = (await runs.getById(run.id))!;
            return converges && sends > 1
                ? const WorkflowGitPromotionSuccess(commitSha: 'abc')
                : const WorkflowGitPromotionConflict(conflictingFiles: ['file'], details: 'both changed file');
          },
        );
        final outcome = converges ? WorkflowRunStatus.completed : WorkflowRunStatus.failed;
        final first = service();
        await _recover(first, run.id, outcome);
        expect(sends, 2);
        final gate = File(p.join(fixture.root.path, 'workspace', 'gate'));
        expect(await gate.readAsLines(), hasLength(2));
        await first.dispose();

        // A server stop after the serial promotion was recorded and before the run's next checkpoint.
        expect(await runs.update(checkpoint), isTrue);
        await _recover(service(), run.id, outcome);
        expect(sends, 2, reason: 'a server stop does not authorize a third send');
      },
    );
  }

  test('a serial pass forgets only the settled promotions of its own item', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    addTearDown(db.close);
    final runs = DatabaseWorkflowRunRepository(db);
    final effects = runs.effects;
    const discarded = ['promote:map:s_:1:null', 'promote:map:s_:1:tree'];
    const kept = [
      'promote:map:s_:10:null',
      'promote:map:s_:1:5:null',
      'promote:map:sx:1:null',
      'promote:resolve:_merge_resolve.s_.1:1:null',
      'promote:map:s_:1:unsettled',
    ];
    for (final id in ['serial', 'other']) {
      await runs.insert(_run(id));
      for (final slot in [...discarded, ...kept]) {
        await effects.dispatch(id, slot, [slot], (_) async => {'commit': 'abc'});
      }
    }
    await db.execute("UPDATE workflow_effects SET state='uncertain' WHERE slot LIKE '%unsettled'");
    await effects.discardItemPromotions('serial', 's_', 1);
    Future<List<Object?>> slots(String id) async => [
      for (final row in await db.query('SELECT slot FROM workflow_effects WHERE run_id=?', [id])) row['slot'],
    ];
    expect(await slots('serial'), unorderedEquals(kept));
    expect(await slots('other'), unorderedEquals([...discarded, ...kept]));
  });

  test('a blocked item runs its shell steps again on resume', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final db = await fixture.open(initialize: true);
    addTearDown(db.close);
    final runs = DatabaseWorkflowRunRepository(db);
    const definition = WorkflowDefinition(
      name: 'escalate',
      description: 'Holds an item that does not converge',
      steps: [
        WorkflowStep(
          id: 'before',
          name: 'Before',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['prepare'],
        ),
        WorkflowStep(
          id: 'prepare',
          name: 'Prepare',
          taskType: WorkflowTaskType.bash,
          prompts: ['echo {{context.map.item}} >> prepare'],
        ),
        WorkflowStep(
          id: 'stories',
          name: 'Stories',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          foreachSteps: ['gate', 'loop'],
        ),
        WorkflowStep(
          id: 'gate',
          name: 'Gate',
          taskType: WorkflowTaskType.bash,
          prompts: ['echo {{context.map.item}} >> gate'],
        ),
        WorkflowStep(id: 'loop', name: 'Loop', taskType: WorkflowTaskType.loop),
        WorkflowStep(
          id: 'fix',
          name: 'Fix',
          taskType: WorkflowTaskType.bash,
          prompts: [
            'echo {{context.map.item}} >> fix; if test {{context.map.item}} = a -o -f fixed; then printf 0; else printf 1; fi',
          ],
          outputs: {'findings': OutputConfig()},
        ),
      ],
      loops: [
        WorkflowLoop(
          id: 'loop',
          steps: ['fix'],
          maxIterations: 1,
          exitGate: 'findings == 0',
          onMaxIterations: 'escalate',
        ),
      ],
    );
    final service = _gitService(db, fixture.root);
    final run = _itemRun('held', definition, items: ['a', 'b']);
    await runs.insert(run);
    await _recover(service, run.id, WorkflowRunStatus.awaitingApproval);
    final workspace = p.join(fixture.root.path, 'workspace');
    Future<List<String>> trace(String step) => File(p.join(workspace, step)).readAsLines();
    expect(await trace('fix'), ['a', 'b']);

    await File(p.join(workspace, 'fixed')).writeAsString('');
    await service.resume(run.id);
    await _settled(service, run.id, WorkflowRunStatus.completed);
    expect(await trace('gate'), ['a', 'b', 'b']);
    expect(await trace('fix'), ['a', 'b', 'b']);
    expect(await trace('prepare'), ['a', 'b']);
  });

  test('reopens only the committed connected checkpoint', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final app = await _serve(fixture, initialize: true);
    final db = await fixture.observe();
    const definition = WorkflowDefinition(
      name: 'decision-check',
      description: 'Apply once',
      steps: [
        WorkflowStep(
          id: 'map',
          name: 'Map',
          taskType: WorkflowTaskType.foreach,
          mapOver: 'items',
          maxParallel: 1,
          foreachSteps: ['write'],
          outputs: {'results': OutputConfig()},
        ),
        WorkflowStep(
          id: 'write',
          name: 'Write',
          taskType: WorkflowTaskType.bash,
          prompts: [r'echo {{context.map.item}} >> trace; echo "$DARTCLAW_WORKFLOW_OPERATION_ID" >> received'],
        ),
      ],
    );
    final now = DateTime.now();
    const id = 'batch';
    final started = WorkflowRun(
      id: id,
      definitionName: definition.name,
      definitionJson: definition.toJson(),
      startedAt: now,
      updatedAt: now,
      status: WorkflowRunStatus.running,
      origin: const RunOrigin(surface: 'api'),
      variablesJson: const {'BRANCH': 'stable', 'PROJECT': 'restored'},
      contextJson: const {
        'data': {
          'items': ['a', 'b', 'c'],
        },
        'variables': {'BRANCH': 'stable', 'PROJECT': 'restored'},
      },
    );
    await app.runs.insert(started);
    await db.execute(r"""CREATE FUNCTION stop_cursor() RETURNS trigger LANGUAGE plpgsql AS $$
 BEGIN
 IF NEW.execution_cursor_json::jsonb -> 'completedIndices' = '[0,1]'::jsonb THEN
 RAISE EXCEPTION 'checkpoint interrupted';
 END IF;
 RETURN NEW;
 END; $$""");
    await db.execute(
      'CREATE TRIGGER stop_cursor BEFORE UPDATE ON workflow_runs FOR EACH ROW EXECUTE FUNCTION stop_cursor()',
    );
    final events = <int>[];
    final sub = app.runtime.eventBus.on<MapIterationCompletedEvent>().listen((e) {
      if (e.success) events.add(e.iterationIndex);
    });
    addTearDown(sub.cancel);
    await app.runtime.workflowService.recoverIncompleteRuns();
    final snapshot = await _wait(app, id, WorkflowRunStatus.failed);
    expect(snapshot.errorMessage, contains('SQLSTATE P0001'));
    expect(events, [0]);
    expect(snapshot.executionCursor?.completedIndices, [
      0,
    ], reason: 'the foreach controller cannot replace committed cursors after an interrupted write');
    expect(snapshot.executionCursor!.resultSlots[0], isNotNull);
    expect(snapshot.executionCursor!.resultSlots[1], isNull);
    expect(snapshot.executionCursor!.completedSubStepIdsByIndex[1], ['write']);
    final trace = File(p.join(fixture.root.path, 'workspace', 'trace'));
    expect(await trace.readAsLines(), ['a', 'b']);
    final receiver = File(p.join(fixture.root.path, 'workspace', 'received'));
    final calls = await receiver.readAsLines();
    expect(calls, hasLength(2));
    expect(calls.toSet(), hasLength(2));
    for (final operationId in calls) {
      final result = (await db.query('SELECT state,receipt FROM workflow_effects WHERE id=?', [operationId])).single;
      expect(result, {'state': 'confirmed', 'receipt': operationId});
    }
    final sidecar = File(p.join(fixture.root.path, 'workflows', 'runs', id, 'context.json'));
    expect(await sidecar.exists(), isFalse);
    await db.execute('DROP TRIGGER stop_cursor ON workflow_runs');
    final binding = WorkflowWorktreeBinding(
      key: id,
      path: p.join(fixture.root.path, 'protected'),
      branch: 'saved',
      workflowRunId: id,
    );
    await app.runs.setWorktreeBinding(id, binding);
    final bound = (await app.runs.getById(id))!;
    expect(bound.executionCursor!.toJson(), snapshot.executionCursor!.toJson());
    await app.close();
    await db.close();
    final replacement = await fixture.database('replacement', source: fixture.dsn);
    final root = await Directory(p.join(fixture.root.path, 'replacement')).create();
    await PostgresInstallation(fixture.root).marker.copy(PostgresInstallation(root).marker.path);
    await Directory(p.join(root.path, 'workspace')).create();
    final restored = await _serve(fixture, root: root, dsn: replacement);
    expect((await restored.runtime.workflowService.get(id))!.toJson(), bound.toJson());
    final stale = File(p.join(root.path, 'workflows', 'runs', id, 'context.json'));
    await stale.parent.create(recursive: true);
    await stale.writeAsString('{"data":{"items":["stale"]}}');
    await expectLater(
      restored.runtime.workflowService.retry(id),
      throwsA(isA<StateError>().having((e) => e.message, 'authority', contains(binding.path))),
    );
    await Directory(binding.path).create();
    await expectLater(
      restored.runtime.workflowService.retry(id),
      throwsA(isA<StateError>().having((e) => e.message, 'wrong workspace', contains(binding.branch))),
    );
    expect((await restored.runtime.workflowService.get(id))!.toJson(), bound.toJson());
    expect(await trace.readAsLines(), ['a', 'b']);
    await Directory(binding.path).rename(p.join(fixture.root.path, 'untrusted'));
    final checkout = await Directory.systemTemp.createTemp('workflow-authority-');
    addTearDown(() => checkout.delete(recursive: true));
    await _git(checkout.path, ['init', '-b', 'main']);
    await _git(checkout.path, [
      '-c',
      'user.name=Tester',
      '-c',
      'user.email=synthetic@invalid.example',
      'commit',
      '--allow-empty',
      '-m',
      'synthetic',
    ]);
    await _git(checkout.path, ['worktree', 'add', '-b', binding.branch, binding.path]);
    await restored.runtime.projectService.create(name: 'Restored', localPath: checkout.path);
    final projectWorkflows = await Directory(p.join(checkout.path, 'workflows')).create();
    await File(p.join(projectWorkflows.path, 'decision-check.yaml')).writeAsString('''
name: decision-check
description: Changed project override
steps:
  - id: changed
    name: Changed
    type: bash
    prompt: echo changed > changed
''');
    await restored.runtime.workflowRegistry.loadFromDirectory(projectWorkflows.path, projectId: 'restored');
    expect(
      restored.runtime.workflowRegistry.getByName('decision-check', projectId: 'restored')?.description,
      'Changed project override',
    );
    await restored.runtime.workflowService.retry(id);
    final done = await _wait(restored, id, WorkflowRunStatus.completed);
    expect(done.definitionJson, definition.toJson());
    expect(
      await File(p.join(customWorkflowsDir(root.path), 'decision-check.yaml')).readAsString(),
      isNot(contains('trace')),
    );
    expect(done.origin.surface, 'api');
    expect(done.variablesJson, {'BRANCH': 'stable', 'PROJECT': 'restored'});
    expect(await File(p.join(root.path, 'workspace', 'trace')).readAsLines(), ['c']);
    final last = (await File(p.join(root.path, 'workspace', 'received')).readAsLines()).single;
    expect(last, isNotEmpty);
    expect(calls, isNot(contains(last)));
    expect(await stale.readAsString(), '{"data":{"items":["stale"]}}');
    await restored.close();
    final observer = await fixture.observe(dsn: replacement);
    await observer.execute('DROP INDEX workflow_effect_slot_idx');
    await expectLater(
      fixture.open(dataDir: root, dsn: replacement),
      throwsA(isA<StorageException>().having((e) => e.toString(), 'manifest', contains('workflow_effect_slot_idx'))),
    );
    expect((await DatabaseWorkflowRunRepository(observer).getById(id))!.toJson(), done.toJson());
  });
}

Future<WorkflowRun> _wait(TeamServe app, String id, WorkflowRunStatus status) => awaitTeamState(() async {
  final run = await app.runtime.workflowService.get(id);
  if (run?.status == status) return run;
  if (run != null && run.status.terminal) fail('${run.status} ${run.errorMessage}');
  return null;
}, status.name);

const _deliveryDefinition = WorkflowDefinition(
  name: 'deliver',
  description: 'Promotes one item and publishes',
  project: 'repo',
  gitStrategy: WorkflowGitStrategy(
    worktree: WorkflowGitWorktreeStrategy(mode: WorkflowGitWorktreeMode.perMapItem),
    publish: true,
  ),
  steps: [
    WorkflowStep(
      id: 'items-map',
      name: 'Items',
      taskType: WorkflowTaskType.foreach,
      mapOver: 'items',
      foreachSteps: ['write'],
    ),
    WorkflowStep(
      id: 'write',
      name: 'Write',
      taskType: WorkflowTaskType.bash,
      allowedTools: ['file_write'],
      prompts: ['echo {{context.map.item}} >> gate'],
    ),
  ],
);

WorkflowRun _itemRun(String id, WorkflowDefinition definition, {List<String> items = const ['a']}) => _run(id).copyWith(
  definitionJson: definition.toJson(),
  variablesJson: const {'PROJECT': 'repo'},
  contextJson: {
    'data': {'items': items, 'write.branch': 'story', '_workflow.git.integration_branch': 'integration'},
    'variables': const {'PROJECT': 'repo'},
  },
);

/// A workflow engine over [db] whose Git host answers with [publish] and [promote].
WorkflowService _gitService(
  PostgresBackend db,
  Directory root, {
  WorkflowGitPublishResult Function()? publish,
  FutureOr<WorkflowGitPromotionResult> Function()? promote,
}) {
  final eventBus = EventBus();
  addTearDown(eventBus.dispose);
  final taskRows = DatabaseTaskRepository(db);
  final agentExecutions = DatabaseAgentExecutionRepository(db);
  final transactor = DatabaseExecutionRepositoryTransactor(db);
  final tasks = TaskService(
    taskRows,
    agentExecutionRepository: agentExecutions,
    executionTransactor: transactor,
    eventBus: eventBus,
  );
  addTearDown(tasks.dispose);
  final service = WorkflowService(
    repository: DatabaseWorkflowRunRepository(db),
    taskService: tasks,
    messageService: MessageService(baseDir: p.join(root.path, 'sessions')),
    persistencePorts: WorkflowPersistencePorts(
      taskRepository: taskRows,
      agentExecutionRepository: agentExecutions,
      workflowStepExecutionRepository: DatabaseWorkflowStepExecutionRepository(db),
      executionRepositoryTransactor: transactor,
    ),
    turnAdapter: WorkflowTurnAdapter(
      reserveTurn: (_) async => fail('unexpected turn'),
      executeTurn: (_, _, _, {required source}) => fail('unexpected execution'),
      waitForOutcome: (_, _) async => fail('unexpected wait'),
      publishWorkflowBranch: ({
        required runId,
        required projectId,
        required branch,
        required pullRequestBase,
        required pushOnly,
        pullRequest,
      }) async => publish!(),
      promoteWorkflowBranch: ({
        required runId,
        required projectId,
        required branch,
        required integrationBranch,
        required strategy,
        storyId,
      }) async => promote!(),
    ),
    eventBus: eventBus,
    kvService: KvService(filePath: p.join(root.path, 'kv.json')),
    dataDir: root.path,
  );
  addTearDown(service.dispose);
  return service;
}

Future<WorkflowRun> _recover(WorkflowService service, String id, WorkflowRunStatus status) async {
  await service.recoverIncompleteRuns();
  return _settled(service, id, status);
}

Future<WorkflowRun> _settled(WorkflowService service, String id, WorkflowRunStatus status) => awaitTeamState(() async {
  final run = (await service.get(id))!;
  if (run.status != status && run.status.terminal) fail('${run.status} ${run.errorMessage}');
  return run.status == status ? run : null;
}, status.name);
