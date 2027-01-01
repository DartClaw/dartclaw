@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart';
import 'package:dartclaw_runtime/src/runtime/storage_wiring.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show TestPostgresInstallation;
import 'package:test/test.dart';
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show DatabaseWorkflowRunRepository, WorkflowEffects, WorkflowRun;

import '../helpers/factories.dart';
import '../mcp/mcp_test_support.dart' show resultText;
import '../runtime/channel_wiring_test_support.dart' show testChannelWorkBindingProof;
import '../task/task_executor_test_support.dart' show fakeProjectServiceFor;

import 'team_conversations_fixture.dart';

Future<StorageWiring> _wire(
  TestPostgresInstallation fixture,
  PostgresBackend owner,
  EventBus bus, {
  String? Function(RunOrigin)? workRefusal,
}) async {
  final wiring = StorageWiring(
    config: DartclawConfig(server: ServerConfig(dataDir: fixture.root.path)),
    eventBus: bus,
    taskBackendFactory: (_) async => owner,
    serving: true,
    workRefusal: workRefusal,
    personalMemoryEnabled: false,
    exitFn: (code) => fail('serve failed ($code)'),
  );
  addTearDown(wiring.dispose);
  await wiring.wire();
  return wiring;
}

void main() {
  test('checkout and auto-start status atomicity', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final owner = await fixture.open(initialize: true);
    final reader = await fixture.observe();
    final bus = EventBus();
    addTearDown(bus.dispose);
    final storage = await _wire(fixture, owner, bus);
    final service = storage.taskService;
    expect(identical(storage.hostedTaskBackend, owner), isTrue);
    var workers = 0;
    final calls = bus.on<TaskStatusChangedEvent>().listen((event) {
      if (event.newStatus == TaskStatus.running) workers++;
    });
    addTearDown(calls.cancel);
    final events = <DartclawEvent>[];
    final subscription = bus.on<DartclawEvent>().listen(events.add);
    addTearDown(subscription.cancel);
    Future<List<Object?>> snapshot() async => [
      await reader.query('SELECT * FROM tasks ORDER BY id'),
      await reader.query('SELECT * FROM agent_executions ORDER BY id'),
      await reader.query('SELECT * FROM task_events ORDER BY id'),
    ];
    Future<Task> enqueue(String id) => service.create(id: id, title: 'test', description: 'inspect', autoStart: true);
    final queued = await enqueue('trial');
    final previous = await snapshot();
    events.clear();
    await reader.execute('ALTER TABLE task_events ADD CONSTRAINT fault CHECK (false) NOT VALID');
    await expectLater(service.transition(queued.id, TaskStatus.running), throwsA(isA<StorageException>()));
    await expectLater(enqueue('second'), throwsA(isA<StorageException>()));
    expect(await snapshot(), previous);
    expect(events, isEmpty);
    expect(workers, 0);
    await reader.execute('ALTER TABLE task_events DROP CONSTRAINT fault');
    final observations = <Future<void>>[];
    final successful = bus.on<TaskStatusChangedEvent>().listen((event) {
      observations.add(() async {
        final task = await DatabaseTaskRepository(reader).getById(event.taskId);
        expect(task!.status, event.newStatus);
        expect(task.agentExecution?.id, 'ae-${event.taskId}');
        if (event.newStatus == TaskStatus.running) expect(task.agentExecution?.startedAt, task.startedAt);
        expect(
          (await TaskEventService(reader).listForTask(event.taskId)).last.details['newStatus'],
          event.newStatus.name,
        );
      }());
    });
    addTearDown(successful.cancel);
    await service.transition(queued.id, TaskStatus.running);
    await enqueue('second');
    await Future<void>.delayed(Duration.zero);
    await Future.wait(observations);
    expect(observations, hasLength(2));
    expect(workers, 1);
    expect(
      (await owner.query('SELECT pg_backend_pid() AS pid')).single['pid'],
      (await reader.query(
        "SELECT pid FROM pg_locks WHERE locktype='advisory' AND granted AND database=(SELECT oid FROM pg_database WHERE datname=current_database())",
      )).single['pid'],
    );
    await owner.close();
    await reader.execute('DROP INDEX task_effect_slot_idx');
    await expectLater(fixture.open(), throwsA(isA<SchemaIncompatibleException>()));
    expect(await reader.query('SELECT id FROM tasks'), hasLength(2));
  });
  test('reconciles checkout and execution before intake', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final reader = await fixture.observe();
    final bus = EventBus();
    addTearDown(bus.dispose);
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      database: DatabaseConfig(url: fixture.dsn, urlEnvVars: const []),
    );
    final owner = await const InstallationOpener()(config, initialize: true);
    final storage = await _wire(fixture, owner, bus);
    final tasks = storage.taskService;
    Future<Task> checkout(String id) async {
      await tasks.create(id: id, title: id, description: 'inspect', autoStart: true);
      return tasks.transition(id, TaskStatus.running);
    }

    final plain = await checkout('checkout');
    final lost = await checkout('missing');
    final done = await checkout('completed');
    final worker = tasks.effects!;
    var calls = 0;
    final late = Completer<String>();
    final sent = Completer<void>();
    final old = owner.writer!.admit(() async {
      final claim = await worker.claim(lost, 'worker', 'request-lost');
      calls++;
      sent.complete();
      await worker.confirm(claim, await late.future);
    });
    await sent.future;
    final caught = expectLater(old, throwsA(isA<StorageException>()));
    final success = await worker.claim(done, 'worker', 'request-done');
    calls++;
    await worker.confirm(success, 'review');
    final pid = (await owner.query('SELECT pg_backend_pid() AS pid')).single['pid'];
    await reader.query('SELECT pg_terminate_backend(?)', [pid]);
    await awaitTeamState(
      () async =>
          (await reader.query("SELECT status FROM tasks WHERE id='completed'")).single['status'] == 'review' &&
              owner.writer!.isReady
          ? true
          : null,
      'task recovery',
    );
    late.complete('review');
    await caught;
    Future<void> check(TaskService service) async {
      expect((await service.get(plain.id))!.status, TaskStatus.interrupted);
      expect((await service.get(lost.id))!.status, TaskStatus.interrupted);
      expect((await service.get(done.id))!.status, TaskStatus.review);
      expect((await service.get(done.id))!.agentExecutionId, done.agentExecutionId);
      expect((await service.effects!.pending()).single.taskId, lost.id);
      expect((await service.effects!.pending()).single.state, 'uncertain');
      expect(
        (await TaskEventService(reader).listForTask(done.id)).where((e) => e.details['newStatus'] == 'review'),
        hasLength(1),
      );
      await expectLater(service.transition(lost.id, TaskStatus.queued), throwsStateError);
      expect(calls, 2);
    }

    await check(tasks);
    await owner.close();
    final second = await const InstallationOpener()(config);
    addTearDown(second.close);
    var revoked = true;
    final fresh = (await _wire(
      fixture,
      second,
      bus,
      workRefusal: (origin) => revoked && origin.chat != null ? 'revoked' : null,
    )).taskService;
    await check(fresh);
    final origin = RunOrigin(
      surface: 'slack',
      channelType: 'slack',
      recipientId: team,
      sessionKey: SessionKey.groupShared(channelType: 'slack', groupId: team),
      senderId: alexOne,
    );
    revoked = false;
    await fresh.create(id: 'bound', title: 'Work', description: 'Original', origin: origin, autoStart: true);
    await fresh.transition('bound', TaskStatus.running);
    await fresh.transition('bound', TaskStatus.interrupted);
    revoked = true;
    await expectLater(
      fresh.transition('bound', TaskStatus.queued),
      throwsA(isA<StateError>().having((e) => e.message, 'message', contains('revoked'))),
    );
    expect((await fresh.get('bound'))!.deliveryOrigin, origin);
    expect((await fresh.get('bound'))!.status, TaskStatus.interrupted);
    await fresh.transition(plain.id, TaskStatus.queued);
    await fresh.transition(plain.id, TaskStatus.running);
    final unrelated = await fresh.create(id: 'other', title: 'other', description: 'new', autoStart: true);
    await fresh.transition(unrelated.id, TaskStatus.running);
    expect(calls, 2);
  });
  test('reconciles checkout and execution before intake without bypassing worker checks', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final reader = await fixture.observe();
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: await fixture.open(initialize: true));
    Future<void> start(String id, Map<String, Object> policy) async {
      await app.runtime.taskService.create(
        id: id,
        origin: const RunOrigin(surface: 'web'),
        title: id,
        description: 'Inspect',
        autoStart: true,
        configJson: {'needsWorktree': false, 'reviewMode': 'auto-accept', ...policy},
      );
      await app.claude.replyNext('Provider answered', inputTokens: 10, outputTokens: 5);
    }

    await start('budget', {'tokenBudget': 1});
    final receipt = await awaitTeamState(() async {
      final rows = await reader.query("SELECT receipt FROM task_effects WHERE task_id='budget' AND state='settled'");
      return rows.singleOrNull?['receipt'];
    }, 'verified budget decision');
    expect(receipt, 'failed');
    await start('readonly', {'readOnly': true});
    await start('unchecked', {'tokenBudget': 1});
    await awaitTeamState(() async {
      final rows = await reader.query("SELECT id FROM task_effects WHERE state='settled'");
      return rows.length == 3 ? true : null;
    }, 'worker outcomes');
    await app.close();
    await reader.execute(
      "UPDATE task_effects SET state='claimed', receipt=NULL WHERE task_id IN ('readonly','unchecked')",
    );
    await reader.execute("""UPDATE tasks SET status='running',version=e.version FROM task_effects e
       WHERE tasks.id=e.task_id AND e.state='claimed'""");
    await reader.execute("DELETE FROM review_feedback WHERE task_id='readonly'");
    // Simulate the durable provider boundary without a task-level mutation or cost decision.
    await reader.execute("""INSERT INTO conversation_attempts
       (turn_id,session_id,lifetime,request_id,submission_id,revision_id,intent,answer_id,completion_position)
       SELECT e.target,m.session_id,m.lifetime,min(m.id),e.target,e.target,'reply',max(m.id),1
       FROM task_effects e JOIN tasks t ON e.task_id=t.id JOIN agent_executions a ON a.id=t.agent_execution_id
       JOIN messages m ON m.session_id=a.session_id
       WHERE t.id IN ('readonly','unchecked') GROUP BY e.target,m.session_id,m.lifetime""");
    expect(await reader.query('SELECT turn_id FROM conversation_attempts'), hasLength(2));
    final replacement = await const InstallationOpener()(
      DartclawConfig(
        server: ServerConfig(dataDir: fixture.root.path),
        database: DatabaseConfig(url: fixture.dsn, urlEnvVars: const []),
      ),
    );
    addTearDown(replacement.close);
    final pending = await TaskEffects(replacement).pending();
    expect(pending.map((e) => e.taskId), unorderedEquals(['unchecked', 'readonly']));
    for (final effect in pending) {
      expect((await DatabaseTaskRepository(reader).getById(effect.taskId))!.status, TaskStatus.interrupted);
    }
    expect((await DatabaseTaskRepository(reader).getById('budget'))!.status, TaskStatus.failed);
    expect(await reader.query("SELECT id FROM review_feedback WHERE resolution='accept'"), isEmpty);
  });
  test('verifies task files before recovering references', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final bus = EventBus();
    addTearDown(bus.dispose);
    final owner = await fixture.open(initialize: true);
    final reader = await fixture.observe();
    final tasks = (await _wire(fixture, owner, bus)).taskService;
    final effects = tasks.effects!;
    final data = fixture.root.path;
    final repo = await Directory('$data/local').create();
    Future<String> git(List<String> args, {String? dir}) async {
      final result = await Process.run('git', args, workingDirectory: dir ?? repo.path);
      if (result.exitCode != 0) fail('${args.first}: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    await git(['init', '-q', '-b', 'main']);
    await git(['config', 'user.email', 'fixture@example.com']);
    await git(['config', 'user.name', 'Task fixture']);
    await git(['commit', '-q', '--allow-empty', '-m', 'base']);
    final manager = WorktreeManager(
      dataDir: data,
      projectDir: repo.path,
      baseRef: 'main',
      effects: effects,
      taskLookup: tasks.get,
    );
    Future<Task> run(String id) async {
      await tasks.create(id: id, title: id, description: id, autoStart: true);
      return tasks.transition(id, TaskStatus.running);
    }

    final checkout = await run('checkout');
    final other = await run('edited');
    final sample = await run('sample');
    final workspace = await Directory('$data/source').create();
    await File('${workspace.path}/report.txt').writeAsString('original');
    final collector = ArtifactCollector(tasks: tasks, dataDir: repo.path, sessionsDir: repo.path);
    await reader.execute('ALTER TABLE task_artifacts ADD CONSTRAINT cut CHECK(false) NOT VALID');
    await expectLater(collector.collect(sample, executionDirectory: workspace.path), throwsA(isA<StorageException>()));
    await reader.execute('ALTER TABLE task_artifacts DROP CONSTRAINT cut');
    await reader.execute('ALTER TABLE tasks ADD CONSTRAINT cut CHECK(worktree_json IS NULL) NOT VALID');
    for (final task in [checkout, other]) {
      await expectLater(manager.create(task.id), throwsA(isA<StorageException>()));
      expect((await tasks.get(task.id))!.worktreeJson, isNull);
    }
    await reader.execute('ALTER TABLE tasks DROP CONSTRAINT cut');
    final pending = await effects.pending();
    expect(pending, hasLength(3));
    final later = File('${pending.singleWhere((e) => e.taskId == other.id).target}/later');
    await later.writeAsString('keep');
    await effects.reconcile();
    expect((await tasks.get(checkout.id))!.worktreeJson!['branch'], 'dartclaw/task-checkout');
    expect((await tasks.get(other.id))!.worktreeJson, isNull);
    expect((await effects.pending()).single.state, 'conflict');
    await expectLater(manager.create(other.id), throwsStateError);
    expect(await later.readAsString(), 'keep');
    final artifact = (await tasks.listArtifacts(sample.id)).single;
    expect(await File(artifact.path).readAsString(), 'original');
    await effects.reconcile();
    expect(await tasks.listArtifacts(sample.id), hasLength(1));
    await File(artifact.path).writeAsString('other');
    await expectLater(tasks.getArtifact(artifact.id), throwsStateError);
    expect(await File(artifact.path).readAsString(), 'other');
    await File(artifact.path).delete();
    await expectLater(tasks.listArtifacts(sample.id), throwsStateError);
  });
  test('reconciles task accept effects without replay', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final bus = EventBus();
    addTearDown(bus.dispose);
    final owner = await fixture.open(initialize: true);
    final reader = await fixture.observe();
    final tasks = (await _wire(fixture, owner, bus)).taskService;
    final effects = tasks.effects!;
    final data = fixture.root.path;
    final repo = await Directory('$data/local').create();
    Future<String> git(List<String> args, {String? dir}) async {
      final result = await Process.run('git', args, workingDirectory: dir ?? repo.path);
      if (result.exitCode != 0) fail('${args.first}: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    await git(['init', '-q', '-b', 'main']);
    await git(['config', 'user.email', 'fixture@example.com']);
    await git(['config', 'user.name', 'Task fixture']);
    await git(['commit', '-q', '--allow-empty', '-m', 'base']);
    final manager = WorktreeManager(
      dataDir: data,
      projectDir: repo.path,
      baseRef: 'main',
      effects: effects,
      taskLookup: tasks.get,
    );
    final server = await Directory('$data/receiver.git').create();
    await git(['init', '-q', '--bare', server.path]);
    await git(['remote', 'add', 'origin', 'git@github.com:u/my-app.git']);
    await git(['update-ref', 'refs/remotes/origin/main', 'main']);
    final project = makeProject(
      id: 'my-app',
      localPath: repo.path,
      remoteUrl: 'git@github.com:u/my-app.git',
      credentialsRef: 'github-main',
      pr: const PrConfig(strategy: PrStrategy.githubPr, labels: ['gate']),
    );
    var created = 0, labels = 0, pushes = 0;
    final creator = PrCreator(
      credentials: const CredentialsConfig(
        entries: {'github-main': CredentialEntry.githubToken(token: 'synthetic', repository: 'u/my-app')},
      ),
      apiRunner: (method, uri, {required headers, body}) async {
        if (uri.path.endsWith('/labels')) {
          labels++;
          return (statusCode: 422, body: '{}');
        }
        created++;
        return (statusCode: 201, body: '{"html_url":"https://github.com/u/my-app/pull/42","number":42}');
      },
    );
    Future<Task> prepare(String id, {bool external = false}) async {
      await tasks.create(id: id, title: id, description: id, autoStart: true);
      await tasks.transition(id, TaskStatus.running);
      final tree = await manager.create(id);
      await File('${tree.path}/$id.txt').writeAsString('edited');
      await git(['add', '.'], dir: tree.path);
      await git(['commit', '-m', 'task'], dir: tree.path);
      if (external) await tasks.updateFields(id, projectId: project.id);
      return tasks.transition(id, TaskStatus.review);
    }

    final held = await prepare('late', external: true);
    final local = await prepare('merge');
    final remote = await prepare('remote', external: true);
    final service = TaskReviewService(
      tasks: tasks,
      dataDir: data,
      worktreeManager: manager,
      mergeExecutor: MergeExecutor(projectDir: repo.path),
      baseRef: 'main',
      projectService: fakeProjectServiceFor(project),
      remotePushService: RemotePushService(
        processRunner:
            (args, {workingDirectory, plan = const EmptyProcessEnvironmentPlan(), noSystemConfig = true}) async {
              if (args.contains('push')) {
                pushes++;
                return runGit(['push', server.path, args.last], workingDirectory: repo.path);
              }
              return runGit(args, workingDirectory: workingDirectory, plan: plan, noSystemConfig: noSystemConfig);
            },
      ),
      prCreator: creator,
    );
    Future<ReviewResult> accept(Task task) =>
        service.review(task.id, 'accept', trigger: 'user', resolver: webReviewResolver, comment: 'reviewed');
    await reader.execute("ALTER TABLE task_effects ADD CONSTRAINT stop CHECK(phase <> 'push') NOT VALID");
    expect(await accept(held), isA<ReviewActionFailed>());
    expect(pushes, 0);
    expect(await effects.pending(), isEmpty);
    await reader.execute('ALTER TABLE task_effects DROP CONSTRAINT stop');
    final mine = File('${repo.path}/merge.txt')..writeAsStringSync('mine');
    expect(
      await accept(local),
      isA<ReviewActionFailed>().having((result) => result.message, 'message', contains('merge.txt')),
    );
    expect(mine.readAsStringSync(), 'mine');
    expect(await effects.pending(), isEmpty, reason: 'a refused merge must leave the task acceptable');
    mine.deleteSync();
    await reader.execute('ALTER TABLE review_feedback ADD CONSTRAINT cut CHECK(false) NOT VALID');
    for (final task in [local, remote]) {
      expect(await accept(task), isA<ReviewActionFailed>());
      expect((await tasks.get(task.id))!.status, TaskStatus.review);
      expect(Directory(task.worktree!.path!).existsSync(), isTrue);
    }
    await reader.execute('ALTER TABLE review_feedback DROP CONSTRAINT cut');
    expect((pushes, created, labels), (1, 1, 1));
    final head = await git(['rev-parse', 'main']);
    expect(await git(['show', 'main:merge.txt']), 'edited');
    expect(await git(['show', 'dartclaw/task-remote:remote.txt'], dir: server.path), 'edited');
    expect((await tasks.listArtifacts(remote.id)).single.path, endsWith('/42'));
    await effects.reconcile();
    await effects.reconcile();
    for (final task in [local, remote]) {
      expect((await tasks.get(task.id))!.status, TaskStatus.accepted);
      expect(
        (await reader.query('SELECT text FROM review_feedback WHERE task_id=?', [task.id])).single['text'],
        'reviewed',
      );
      expect(await accept(task), isA<ReviewInvalidTransition>());
    }
    expect(await git(['rev-parse', 'main']), head);
    expect((pushes, created, labels), (1, 1, 1));
    await reader.execute(
      "ALTER TABLE task_effects ADD CONSTRAINT lost CHECK(phase <> 'pr' OR state <> 'confirmed') NOT VALID",
    );
    expect(await accept(held), isA<ReviewActionFailed>());
    await reader.execute('ALTER TABLE task_effects DROP CONSTRAINT lost');
    await effects.reconcile();
    final pending = (await effects.pending(taskId: held.id)).single;
    expect(pending.phase, 'pr');
    await expectLater(tasks.delete(held.id), throwsStateError);
    expect(
      await service.review(held.id, 'reject', trigger: 'web', resolver: webReviewResolver),
      isNot(isA<ReviewSuccess>()),
    );
    expect(await accept(held), isA<ReviewInvalidTransition>());
    expect((pushes, created, labels), (2, 2, 1));
    expect((await tasks.get(held.id))!.status, TaskStatus.review);
    expect(await effects.inspect(pending.id), pending);
    await expectLater(tasks.updateFields(held.id, title: 'changed'), throwsStateError);
    await owner.close();
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      database: DatabaseConfig(url: fixture.dsn, urlEnvVars: const []),
    );
    final install = await const InstallationOpener()(config);
    addTearDown(install.close);
    final offline = TaskEffects.offline(install);
    for (final receipt in [
      'https://github.com/wrong/repo/pull/42',
      'https://github.com/u/my-app/pull/../../../wrong/repo/pull/42',
    ]) {
      await expectLater(
        offline.resolve(pending, operationId: pending.id, target: pending.target, receipt: receipt),
        throwsStateError,
        reason: receipt,
      );
    }
    for (var i = 0; i < 2; i++) {
      final result = await offline.resolve(
        pending,
        operationId: pending.id,
        target: pending.target,
        receipt: 'https://github.com/u/my-app/pull/42',
      );
      expect(result.state, 'settled');
    }
    expect((await DatabaseTaskRepository(reader).getById(held.id))?.status, TaskStatus.accepted);
    expect((pushes, created, labels), (2, 2, 1));
  });
  test('a merge commit Git refuses leaves the project open to other tasks', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final bus = EventBus();
    addTearDown(bus.dispose);
    final tasks = (await _wire(fixture, await fixture.open(initialize: true), bus)).taskService;
    final data = fixture.root.path;
    final repo = await Directory('$data/local').create();
    Future<String> git(List<String> args, {String? dir}) async {
      final result = await Process.run('git', args, workingDirectory: dir ?? repo.path);
      if (result.exitCode != 0) fail('${args.first}: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    await git(['init', '-q', '-b', 'main']);
    await git(['config', 'user.email', 'fixture@example.com']);
    await git(['config', 'user.name', 'Task fixture']);
    await git(['commit', '-q', '--allow-empty', '-m', 'base']);
    final manager = WorktreeManager(
      dataDir: data,
      projectDir: repo.path,
      baseRef: 'main',
      effects: tasks.effects,
      taskLookup: tasks.get,
    );
    for (final id in ['first', 'second']) {
      await tasks.create(id: id, title: id, description: id, autoStart: true);
      await tasks.transition(id, TaskStatus.running);
      final tree = await manager.create(id);
      await File('${tree.path}/$id.txt').writeAsString('edited');
      await git(['add', '.'], dir: tree.path);
      await git(['commit', '-q', '-m', 'task'], dir: tree.path);
      await tasks.transition(id, TaskStatus.review);
    }
    final service = TaskReviewService(
      tasks: tasks,
      dataDir: data,
      worktreeManager: manager,
      mergeExecutor: MergeExecutor(projectDir: repo.path),
      baseRef: 'main',
    );
    Future<ReviewResult> accept(String id) =>
        service.review(id, 'accept', trigger: 'user', resolver: webReviewResolver, comment: 'reviewed');

    await git(['config', 'gpg.program', 'false']);
    await git(['config', 'commit.gpgSign', 'true']);
    expect(
      await accept('first'),
      isA<ReviewActionFailed>().having((result) => result.message, 'message', contains('gpg failed to sign')),
    );
    expect(await tasks.effects!.pending(), isEmpty);

    await git(['config', 'commit.gpgSign', 'false']);
    expect(await accept('second'), isA<ReviewSuccess>());
    expect(await git(['show', 'main:second.txt']), 'edited');
    expect(await accept('first'), isA<ReviewSuccess>(), reason: 'a refused merge does not pin the base it saw');
    expect(await git(['show', 'main:first.txt']), 'edited');
  });

  test('separates channel revision outcome and delivery', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final reader = await fixture.observe();
    final app = TeamServe(fixture.root);
    addTearDown(app.close);
    await app.restart(dreaming: false, backend: await fixture.open(initialize: true));
    final tasks = app.runtime.taskService;
    await tasks.create(
      id: 'actual-worker',
      origin: const RunOrigin(surface: 'web'),
      title: 'Inspect',
      description: 'Give a review summary',
      autoStart: true,
      configJson: const {'needsWorktree': false},
    );
    await app.claude.replyNext('Worker completed');
    final prior = await awaitTeamState(() async {
      final status = (await tasks.get('actual-worker'))!.status;
      return status == TaskStatus.running ? null : status;
    }, 'ordinary worker review');
    expect(
      prior,
      TaskStatus.review,
      reason:
          '${await reader.query("SELECT details FROM task_events WHERE task_id=?", ['actual-worker'])} ${(await tasks.get('actual-worker'))!.configJson}',
    );
    expect(await reader.query("SELECT phase,state,receipt FROM task_effects WHERE task_id='actual-worker'"), [
      {'phase': 'worker', 'state': 'settled', 'receipt': 'review'},
    ]);
    await app.message('Hold the revision in this thread');
    await app.reply('Ready for a review');
    final session = await app.session(firstThread);
    final origin = RunOrigin(
      surface: 'slack',
      channelType: 'slack',
      recipientId: team,
      sessionKey: session.channelKey,
      senderId: alexOne,
      threadId: '$team:$firstThread',
      admittingRow: const AllowlistRowRef(ChannelType.slack, AllowlistKind.group, team),
      workBindingProof: testChannelWorkBindingProof(
        DartclawConfig(
          server: ServerConfig(dataDir: fixture.root.path),
          agent: const AgentConfig(provider: 'claude'),
        ),
      ),
    );
    expect(app.channels.currentRowFor(origin), isNotNull, reason: '${session.channelKey}');
    expect(app.channels.currentWorkRowFor(origin), isNotNull, reason: 'provider');
    var number = 0;
    Future<String> createReview() async {
      // Only the push-back should reach the worker. A poll during the synthetic
      // queued transition races the fixture for the task's session revision.
      final executor = app.runtime.taskExecutor!;
      executor.stopPolling();
      await executor.drain();
      final id = 'review-${++number}';
      await tasks.create(id: id, title: 'Check', description: 'Revise the team decision', origin: origin);
      await tasks.transition(id, TaskStatus.queued);
      await tasks.transition(id, TaskStatus.running);
      await tasks.transition(id, TaskStatus.review);
      executor.start();
      final comment = await app.rpc('task_review', {
        'task_id': id,
        'action': 'push_back',
        'feedback': 'Check the assertions.',
      });
      expect(comment['isError'], isNot(isTrue), reason: resultText(comment));
      return id;
    }

    var attempts = 0;
    final seen = Completer<String>();
    final first = await createReview();
    app.beforeDelivery = (post) async {
      if (!post.text.contains('Revised answer')) return;
      attempts++;
      final row = (await reader.query('SELECT status FROM tasks WHERE id=?', [first])).single;
      if (!seen.isCompleted) seen.complete(row['status'] as String);
      throw const SocketException('Lost receipt');
    };
    await app.claude.replyNext('Revised answer');
    expect(await seen.future.timeout(const Duration(seconds: 6)), 'review');
    final second = await createReview();
    await app.claude.loseProcessDuringRequest();
    await awaitTeamState(
      () async => (await tasks.get(second))!.status == TaskStatus.interrupted ? true : null,
      'revision failure',
    );
    final sent = await createReview();
    await app.claude.replyNext('Delivery succeeded');
    await app.postMatching(0, (post) => post.text.contains('Delivery succeeded') && post.thread == firstThread);
    expect((await tasks.get(sent))!.status, TaskStatus.review);
    final revoked = await createReview();
    await app.claude.waitForNextRequest();
    app.channels.channelManager!.revokeGroup(ChannelType.slack, team);
    await app.claude.replyNext('Now inaccessible');
    final state = await awaitTeamState(() async {
      final status = (await tasks.get(revoked))!.status;
      return status == TaskStatus.running ? null : status;
    }, 'revision after revocation');
    expect(
      state,
      TaskStatus.review,
      reason: '${await reader.query("SELECT phase,state,receipt FROM task_effects WHERE task_id=?", [revoked])}',
    );
    expect(app.channels.currentRowFor(origin), isNull);
    expect(app.posts.where((p) => p.text.contains('Now inaccessible')), isEmpty);
    expect(app.claude.requests, hasLength(6));
    expect(attempts, 1);
    expect(await tasks.effects!.pending(), isEmpty);
    await app.close();
    final fresh = await fixture.open();
    await app.restart(dreaming: false, backend: fresh);
    expect((await app.runtime.taskService.get(sent))!.status, TaskStatus.review);
    expect((await app.runtime.taskService.get(revoked))!.status, TaskStatus.review);
    expect((await app.runtime.taskService.get(first))!.status, TaskStatus.review);
    expect((await app.runtime.taskService.get(second))!.status, TaskStatus.interrupted);
    expect(
      await reader.query(
        "SELECT text FROM review_feedback WHERE resolution='push_back' AND text='Check the assertions.'",
      ),
      hasLength(4),
    );
    expect(app.claude.requests, isEmpty);
    expect(attempts, 1);
  });
  test('addresses task recovery by identity', () async {
    final fixture = await TestPostgresInstallation.create(addTearDown);
    final reader = await fixture.observe();
    final bus = EventBus();
    addTearDown(bus.dispose);
    final config = DartclawConfig(
      server: ServerConfig(dataDir: fixture.root.path),
      database: DatabaseConfig(url: fixture.dsn, urlEnvVars: const []),
    );
    final owner = await const InstallationOpener()(config, initialize: true);
    final storage = await _wire(fixture, owner, bus);
    final tasks = storage.taskService;
    Future<Task> checkout(String id) async {
      await tasks.create(id: id, title: id, description: 'inspect', autoStart: true);
      return tasks.transition(id, TaskStatus.running);
    }

    final effects = tasks.effects!;
    final at = DateTime.now().toUtc();
    await DatabaseWorkflowRunRepository(owner).insert(
      WorkflowRun(
        id: 'run-proof',
        definitionName: 'evidence',
        status: WorkflowRunStatus.completed,
        startedAt: at,
        updatedAt: at,
        completedAt: at,
      ),
    );
    final approved = await checkout('proof');
    final noWork = await checkout('clear');
    for (final task in [approved, noWork]) {
      await owner.execute("UPDATE tasks SET workflow_run_id='run-proof',step_index=0 WHERE id=?", [task.id]);
      await owner.execute(
        "INSERT INTO workflow_step_executions(task_id,agent_execution_id,workflow_run_id,step_index,step_id) VALUES (?,?,'run-proof',0,'approval')",
        [task.id, task.agentExecutionId],
      );
      await tasks.addArtifact(
        id: 'row-${task.id}',
        taskId: task.id,
        name: 'info',
        kind: ArtifactKind.data,
        path: 'info',
      );
    }
    final a = await effects.claim(approved, 'worker', 'actual-turn');
    final b = await effects.claim(noWork, 'worker', 'retired-turn');
    expect(await TaskEffects(reader).inspect(a.id), a);
    await expectLater(
      TaskEffects(reader).resolve(a, operationId: a.id, target: a.target, receipt: 'review'),
      throwsStateError,
    );
    await expectLater(tasks.updateFields(a.taskId, title: 'replaced'), throwsStateError);
    await expectLater(tasks.transition(a.taskId, TaskStatus.cancelled), throwsStateError);
    late String operation;
    await expectLater(
      WorkflowEffects(owner).dispatch('run-proof', 'bash:proof:{}', ['git', 'push'], (id) async {
        operation = id;
        throw StateError('lost workflow response');
      }),
      throwsStateError,
    );
    await owner.close();
    final installation = await const InstallationOpener()(config);
    // A held workflow keeps its child and checkout in place until evidence arrives.
    expect((await reader.query("SELECT status FROM tasks WHERE id='proof'")).single['status'], 'running');
    final workflow = WorkflowEffects(installation);
    final held = (await workflow.inspect(operation))!;
    await workflow.resolve(
      held,
      operationId: operation,
      target: held.target,
      receipt: 'verified remote head',
      result: {
        'success': true,
        'outputs': {'proof.status': 'success', 'proof.exitCode': 0, 'proof.tokenCount': 0, 'proof.workdir': '/repo'},
      },
    );
    await TaskEffects(installation).reconcile();
    addTearDown(installation.close);
    final offline = TaskEffects.offline(installation);
    final unresolved = (await offline.inspect(a.id))!;
    final clear = (await offline.inspect(b.id))!;
    expect(await offline.pending(), hasLength(2));
    await expectLater(
      offline.resolve(unresolved, operationId: b.id, target: a.target, receipt: 'review'),
      throwsStateError,
    );
    await expectLater(
      offline.resolve(unresolved, operationId: a.id, target: 'wrong', receipt: 'review'),
      throwsStateError,
    );
    await expectLater(offline.resolve(clear, operationId: b.id, target: b.target), throwsStateError);
    await expectLater(offline.resolve(a, operationId: a.id, target: a.target, receipt: 'review'), throwsStateError);
    await expectLater(
      offline.resolve(unresolved, operationId: a.id, target: a.target, receipt: 'review', excludedLateCompletion: true),
      throwsStateError,
    );
    expect(await offline.pending(), hasLength(2));
    for (var repeat = 0; repeat < 2; repeat++) {
      expect(
        (await offline.resolve(unresolved, operationId: a.id, target: a.target, receipt: 'review')).state,
        'settled',
      );
      expect(
        (await offline.resolve(clear, operationId: b.id, target: b.target, excludedLateCompletion: true)).state,
        'resumable',
      );
    }
    expect(await offline.pending(), isEmpty);
    await expectLater(
      offline.resolve(unresolved, operationId: a.id, target: a.target, receipt: 'failed'),
      throwsStateError,
    );
    final reopened = (await _wire(fixture, installation, bus)).taskService;
    expect((await reopened.get(approved.id))!.status, TaskStatus.review);
    expect((await reopened.get(noWork.id))!.status, TaskStatus.interrupted);
    expect(
      (await reader.query(
        "SELECT id FROM task_events WHERE task_id='proof' AND details::jsonb->>'newStatus'='review'",
      )),
      hasLength(1),
    );
    await reopened.transition(noWork.id, TaskStatus.queued);
    await reopened.transition(noWork.id, TaskStatus.running);
    final review = TaskReviewService(tasks: reopened);
    final result = await review.review(
      approved.id,
      'reject',
      trigger: 'web',
      resolver: webReviewResolver,
      comment: 'retained',
    );
    expect(result, isA<ReviewSuccess>());
    final rejected = (result as ReviewSuccess).task;
    for (final task in [approved, noWork]) {
      final linked = await reopened.get(task.id);
      expect(linked!.workflowRunId, 'run-proof');
      expect(linked.workflowStepExecution!.agentExecutionId, task.agentExecutionId);
      expect((await reopened.listArtifacts(task.id)).single.id, 'row-${task.id}');
    }
    await reopened.delete(approved.id);
    for (final table in ['workflow_step_executions', 'task_artifacts']) {
      expect(await reader.query('SELECT task_id FROM $table'), [
        {'task_id': noWork.id},
      ]);
    }
    expect(await reopened.get(approved.id), isNull);
    expect((await reader.query("SELECT task_id FROM task_events WHERE task_id='proof'")), isNotEmpty);
    expect(await reader.query("SELECT text FROM review_feedback WHERE task_id='proof'"), [
      {'text': 'retained'},
    ]);
    expect(await reader.query('SELECT id FROM agent_executions WHERE id=?', [approved.agentExecutionId]), hasLength(1));
    expect(await offline.inspect(b.id), isNotNull);
    expect(
      await reader.query('SELECT id,task_id,version,phase,state,receipt FROM task_effects'),
      unorderedEquals([
        {
          'id': a.id,
          'task_id': approved.id,
          'version': a.version,
          'phase': 'worker',
          'state': 'settled',
          'receipt': 'review',
        },
        {
          'id': b.id,
          'task_id': noWork.id,
          'version': b.version,
          'phase': 'worker',
          'state': 'resumable',
          'receipt': null,
        },
        {
          'id': isNotEmpty,
          'task_id': rejected.id,
          'version': rejected.version,
          'phase': 'retirement',
          'state': 'settled',
          'receipt': rejected.completedAt!.toUtc().toIso8601String(),
        },
      ]),
    );
  });
}
