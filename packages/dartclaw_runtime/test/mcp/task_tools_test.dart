import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' hide TurnManager, TurnRunner;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show MergeConflict, MergeExecutor, MergeSuccess;
import 'package:dartclaw_runtime/src/mcp/mcp_server.dart';
import 'package:dartclaw_runtime/src/mcp/task_tools.dart';
import 'package:dartclaw_runtime/src/task/task_review_service.dart';
import 'package:dartclaw_runtime/src/task/task_service.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart' show FakeGuard, InMemoryTaskRepository;
import 'package:test/test.dart';

import '../guard_audit_test_support.dart';
import '../task/task_review_test_support.dart';
import '../task/channel_notification_test_support.dart';
import '../task/task_executor_test_support.dart' show initGitRepo;
import 'mcp_test_support.dart';

/// The four tools this suite covers, in registration order.
const _taskToolNames = ['task_create', 'task_review', 'task_list', 'review_list'];

Task _task({
  required String id,
  required TaskStatus status,
  String title = 'Task',
  DateTime? createdAt,
  Map<String, dynamic>? worktreeJson,
  RunOrigin? origin,
}) => Task(
  id: id,
  title: title,
  description: 'Description of $id',
  status: status,
  createdAt: createdAt ?? DateTime.parse('2026-01-01T00:00:00Z'),
  worktreeJson: worktreeJson,
  configJson: {if (origin != null) 'origin': origin.toJson()},
);

void main() {
  late Directory tempDir;
  late InMemoryTaskRepository repo;
  late TaskService tasks;
  late RecordingGuardAuditLogger audit;
  late RecordingGuardAuditLogger gateAudit;
  var adminSenders = <String>[];

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_task_tools_');
    repo = InMemoryTaskRepository();
    tasks = TaskService(repo);
    audit = RecordingGuardAuditLogger();
    gateAudit = RecordingGuardAuditLogger();
    adminSenders = [];
  });

  tearDown(() async {
    await tasks.dispose();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  TaskReviewService reviewService({MergeExecutor? mergeExecutor}) => TaskReviewService(
    tasks: tasks,
    workAuthority: loadedNotificationOrigin,
    mergeExecutor: mergeExecutor,
    dataDir: tempDir.path,
  );

  /// Registers the four real tools on the real dispatch seam.
  ///
  /// Guard evaluation and audit come from [McpProtocolHandler]; nothing in the
  /// tools participates, which is what the negative controls prove.
  McpProtocolHandler handlerWith({GuardChain? chain, GuardAuditLogger? sink, MergeExecutor? mergeExecutor}) =>
      McpProtocolHandler(guardChain: chain, auditLogger: sink)
        ..registerTool(TaskCreateTool(tasks: tasks))
        ..registerTool(
          TaskReviewTool(
            reviews: reviewService(mergeExecutor: mergeExecutor),
            isAdmin: GovernanceConfig(adminSenders: adminSenders).isAdmin,
            auditLogger: gateAudit,
          ),
        )
        ..registerTool(TaskListTool(tasks: tasks))
        ..registerTool(ReviewListTool(tasks: tasks));

  McpProtocolHandler passingHandler({MergeExecutor? mergeExecutor}) => handlerWith(
    chain: GuardChain(guards: [FakeGuard.pass()]),
    sink: audit,
    mergeExecutor: mergeExecutor,
  );

  group('S01 task_create creates a task through the existing service', () {
    test('both calls return the full ID and status, and each dispatch wrote one allow entry', () async {
      final handler = passingHandler();

      final draft = resultPayload(
        toolResult(
          await callTool(
            handler,
            'task_create',
            arguments: {'title': 'Draft task', 'description': 'Leave it in draft'},
          ),
        ),
      );
      final queued = resultPayload(
        toolResult(
          await callTool(
            handler,
            'task_create',
            arguments: {'title': 'Queued task', 'description': 'Start it now', 'auto_start': true},
          ),
        ),
      );

      expect(draft['status'], 'draft');
      expect(queued['status'], 'queued');

      final stored = await tasks.list();
      expect(stored.map((task) => task.id).toSet(), {draft['task_id'], queued['task_id']});
      expect(stored.map((task) => task.createdBy).toSet(), {
        taskToolPrincipal,
      }, reason: 'the creator is host-chosen; no argument can spell it');
      // The full ID is what makes a later task_review resolvable without a
      // prefix match, so a truncated one would defeat the whole surface.
      expect(draft['task_id'], stored.firstWhere((task) => task.title == 'Draft task').id);

      expect(audit.entries.map((entry) => (entry.tool, entry.decision)), [
        ('task_create', 'allow'),
        ('task_create', 'allow'),
      ]);
    });

    test('a retired category argument is refused by the closed schema', () async {
      final schema = TaskCreateTool(tasks: tasks).inputSchema;
      expect(schema['properties'] as Map, isNot(contains('type')));

      final response = await callTool(
        passingHandler(),
        'task_create',
        arguments: {'title': 'Research', 'description': 'Investigate', 'type': 'research'},
      );

      expect((response['error'] as Map<String, dynamic>)['code'], -32602);
      expect(await tasks.list(), isEmpty);
    });
  });

  group('task_create records the chat origin of the turn that asked for the task', () {
    Future<Task> createDuring(TurnProvenance? turn) async {
      await callTool(
        passingHandler().forCaller(harnessRunning(() => turn)),
        'task_create',
        arguments: {'title': 'Origin task', 'description': 'Carry the requester.'},
      );
      return (await tasks.list()).single;
    }

    test('the origin names channel, recipient, thread, session and the host-recorded sender', () async {
      final task = await createDuring(
        TurnProvenance.channel(
          channelType: ChannelType.slack,
          sessionKey: 'agent:main:group:slack:C0ENG',
          recipientId: 'C0ENG',
          threadId: 'T1',
          senderId: 'U07',
        ),
      );

      expect(
        task.origin,
        const RunOrigin(
          surface: 'slack',
          channelType: 'slack',
          recipientId: 'C0ENG',
          threadId: 'T1',
          sessionKey: 'agent:main:group:slack:C0ENG',
          senderId: 'U07',
        ),
      );
    });

    test('a turn with no sender records an origin with no sender rather than inventing one', () async {
      final task = await createDuring(
        TurnProvenance.channel(channelType: ChannelType.googlechat, sessionKey: 'k', recipientId: 'spaces/A'),
      );

      final origin = task.origin;
      expect(origin.senderId, isNull);
      expect(origin.toJson(), isNot(contains('admittingRow')));
    });

    for (final delegated in [false, true]) {
      test('copies the admitting row from a ${delegated ? 'delegated' : 'live'} channel turn', () async {
        final task = await createDuring(
          TurnProvenance.channel(
            channelType: ChannelType.slack,
            recipientId: 'C0ENG',
            sessionKey: 'agent:main:group:slack:C0ENG',
            admittingRow: AllowlistRowRef.parse('channel:slack:group:C0ENG'),
            delegated: delegated,
          ),
        );
        expect(task.configJson['origin'], containsPair('admittingRow', 'channel:slack:group:C0ENG'));
      });
    }

    test('a web turn records web with its session key only, and a caller with no turn records mcp', () async {
      expect(
        (await createDuring(const TurnProvenance.web(sessionKey: 'k'))).origin,
        const RunOrigin(surface: 'web', sessionKey: 'k'),
      );
      await tasks.dispose();
      repo = InMemoryTaskRepository();
      tasks = TaskService(repo);

      expect((await createDuring(null)).origin, const RunOrigin(surface: 'mcp'));
    });

    test('a scheduled prompt turn records cron with nothing else', () async {
      expect(
        (await createDuring(const TurnProvenance.cron(jobId: 'nightly'))).origin,
        const RunOrigin(surface: 'cron'),
      );
    });

    test('a channel turn that cannot name its recipient is refused and creates nothing', () async {
      final response = await callTool(
        passingHandler().forCaller(
          harnessRunning(
            () => TurnProvenance.channel(channelType: ChannelType.slack, sessionKey: 'agent:main:group:slack:C1'),
          ),
        ),
        'task_create',
        arguments: {'title': 'Orphan', 'description': 'No recipient.'},
      );

      expect(toolResult(response)['isError'], isTrue);
      expect(await tasks.list(), isEmpty);
    });
  });

  group('S02 task_create cannot spell a security profile, a placement, a budget or a principal', () {
    test('the schema is closed and none of those names is a property', () {
      final schema = TaskCreateTool(tasks: tasks).inputSchema;

      expect(schema['additionalProperties'], false);
      expect((schema['properties'] as Map).keys.toSet(), {
        'title',
        'description',
        'acceptance_criteria',
        'project_id',
        'auto_start',
      });
    });

    test('every host-authority argument is rejected before dispatch and no task is created', () async {
      final handler = passingHandler();
      const forbidden = {
        'config_json': <String, dynamic>{},
        'security_profile': 'restricted',
        'provider': 'claude',
        'model': 'opus',
        'max_tokens': 1000,
        'created_by': 'someone-else',
        'container_profile': 'workspace',
      };

      for (final MapEntry(key: key, value: value) in forbidden.entries) {
        final response = await callTool(
          handler,
          'task_create',
          arguments: {'title': 'Widening attempt', 'description': 'Should never be created', key: value},
        );
        expect(
          (response['error'] as Map<String, dynamic>)['code'],
          -32602,
          reason: '"$key" must be refused by schema validation, not by a runtime blocklist',
        );
      }

      expect(await tasks.list(), isEmpty);
      expect(audit.entries, isEmpty, reason: 'a schema rejection never reaches the dispatch seam');
    });
  });

  group('S03 review_list returns pending reviews oldest-first with full IDs', () {
    setUp(() async {
      // Created out of order so a repository-order pass-through cannot look
      // sorted by accident.
      await repo.insert(
        _task(id: 'r-middle', title: 'Middle', status: TaskStatus.review, createdAt: DateTime.utc(2026, 2, 2)),
      );
      await repo.insert(
        _task(id: 'r-oldest', title: 'Oldest', status: TaskStatus.review, createdAt: DateTime.utc(2026, 1, 1)),
      );
      await repo.insert(
        _task(id: 'r-newest', title: 'Newest', status: TaskStatus.review, createdAt: DateTime.utc(2026, 3, 3)),
      );
      await repo.insert(_task(id: 'q-queued', status: TaskStatus.queued, createdAt: DateTime.utc(2026, 1, 15)));
      await repo.insert(_task(id: 'a-accepted', status: TaskStatus.accepted, createdAt: DateTime.utc(2026, 2, 15)));
    });

    test('the whole list equals exactly the review tasks in ascending creation order', () async {
      final payload = resultPayload(toolResult(await callTool(passingHandler(), 'review_list')));
      final reviews = (payload['reviews'] as List).cast<Map<String, dynamic>>();

      expect(reviews.map((entry) => (entry['task_id'], entry['title'])).toList(), [
        ('r-oldest', 'Oldest'),
        ('r-middle', 'Middle'),
        ('r-newest', 'Newest'),
      ]);
      expect(payload['truncated'], isFalse);
    });

    test('the repository still answers newest-first, so the ordering is the tool\'s own work', () async {
      expect((await tasks.list(status: TaskStatus.review)).map((task) => task.id).toList(), [
        'r-newest',
        'r-middle',
        'r-oldest',
      ]);
    });
  });

  group('S04 "accept the second one" resolves from the listing', () {
    test('the ID at position 2 of review_list is the only task that leaves review', () async {
      await repo.insert(_task(id: 'r-1', status: TaskStatus.review, createdAt: DateTime.utc(2026, 1, 1)));
      await repo.insert(
        _task(id: 'r-2', title: 'Second', status: TaskStatus.review, createdAt: DateTime.utc(2026, 2, 2)),
      );
      await repo.insert(_task(id: 'r-3', status: TaskStatus.review, createdAt: DateTime.utc(2026, 3, 3)));
      final handler = passingHandler();

      final listed = (resultPayload(toolResult(await callTool(handler, 'review_list')))['reviews'] as List)
          .cast<Map<String, dynamic>>();
      final secondId = listed[1]['task_id'] as String;

      final accepted = resultPayload(
        toolResult(await callTool(handler, 'task_review', arguments: {'task_id': secondId, 'action': 'accept'})),
      );

      expect(accepted['task_id'], 'r-2');
      expect(accepted['title'], 'Second');
      expect(accepted['status'], 'accepted');
      expect(
        {for (final task in await tasks.list()) task.id: task.status.name},
        {'r-1': 'review', 'r-2': 'accepted', 'r-3': 'review'},
        reason: 'no prefix resolution and no disambiguation dialog may touch the neighbours',
      );
    });
  });

  test('execution-surface hold names paths and the human web UI or API route', () async {
    final gitRepo = await initGitRepo();
    addTearDown(() => gitRepo.delete(recursive: true));
    await runGit(['checkout', '-b', 'feature'], workingDirectory: gitRepo.path);
    File('${gitRepo.path}/.mcp.json').writeAsStringSync('{}');
    await repo.insert(
      _task(
        id: 'surface',
        status: TaskStatus.review,
        worktreeJson: {'branch': 'feature', 'path': gitRepo.path, 'createdAt': '2026-01-01T00:00:00Z'},
      ),
    );
    final merge = RecordingMergeExecutor(
      result: const MergeSuccess(commitSha: 'unused', commitMessage: 'unused'),
      projectDir: gitRepo.path,
    );
    final result = toolResult(
      await callTool(
        passingHandler(mergeExecutor: merge),
        'task_review',
        arguments: {'task_id': 'surface', 'action': 'accept'},
      ),
    );
    expect(result['isError'], isTrue);
    final payload = resultPayload(result);
    expect(payload['reason'], 'review_required');
    expect(payload['paths'], ['.mcp.json']);
    expect(payload['message'], allOf(contains('person'), contains('web UI'), contains('API')));
    expect((await tasks.get('surface'))!.status, TaskStatus.review);
    expect(merge.callCount, 0);
  });

  group('S05 task_review push-back transitions the task and reports only what it can observe', () {
    test('push_back transitions to running without claiming delivery', () async {
      await repo.insert(_task(id: 'pb-1', status: TaskStatus.review));
      // No PushBackFeedbackDelivery is wired — the stock-install shape — so a
      // response claiming delivery would be reporting something unobserved.
      final payload = resultPayload(
        toolResult(
          await callTool(
            passingHandler(),
            'task_review',
            arguments: {'task_id': 'pb-1', 'action': 'push_back', 'feedback': 'Please add tests'},
          ),
        ),
      );

      expect(payload['status'], 'running');
      expect(payload['action'], 'push_back');
      expect(payload.keys, isNot(contains('delivered')));
      expect(resultPayload(toolResult(await callTool(passingHandler(), 'review_list')))['reviews'], isEmpty);
    });

    test('push_back without feedback is refused by the tool, before the review service', () async {
      await repo.insert(_task(id: 'pb-2', status: TaskStatus.review));

      final result = toolResult(
        await callTool(passingHandler(), 'task_review', arguments: {'task_id': 'pb-2', 'action': 'push_back'}),
      );

      expect(result['isError'], isTrue);
      expect(resultPayload(result)['reason'], 'invalid_request');
      // The review service refuses a blank comment too, so the tool's own
      // message is what separates "the argument contract refused it" from
      // "the lifecycle refused it" — without it this test cannot fail.
      expect(resultPayload(result)['message'], 'feedback is required when action is push_back');
      expect((await tasks.get('pb-2'))!.status, TaskStatus.review);
    });

    test('feedback alongside accept or reject is refused', () async {
      await repo.insert(_task(id: 'pb-3', status: TaskStatus.review));

      final result = toolResult(
        await callTool(
          passingHandler(),
          'task_review',
          arguments: {'task_id': 'pb-3', 'action': 'accept', 'feedback': 'looks good'},
        ),
      );

      expect(result['isError'], isTrue);
      expect(resultPayload(result)['message'], 'feedback is only accepted when action is push_back');
      expect((await tasks.get('pb-3'))!.status, TaskStatus.review, reason: 'a refused call has no side effect');
    });
  });

  group('S06 every ReviewResult failure variant reaches the model as a distinguishable error', () {
    test('unknown ID, non-review status and a merge conflict are distinct and non-destructive', () async {
      final gitRepo = await initGitRepo();
      addTearDown(() => gitRepo.delete(recursive: true));
      await runGit(['branch', 'task/conflict-1'], workingDirectory: gitRepo.path);
      await repo.insert(_task(id: 'draft-1', status: TaskStatus.draft));
      await repo.insert(
        _task(
          id: 'conflict-1',
          status: TaskStatus.review,
          worktreeJson: {'branch': 'task/conflict-1', 'path': gitRepo.path, 'createdAt': '2026-01-01T00:00:00Z'},
        ),
      );
      final conflicted = passingHandler(
        mergeExecutor: RecordingMergeExecutor(
          result: const MergeConflict(conflictingFiles: ['lib/a.dart', 'lib/b.dart'], details: 'merge conflict'),
          projectDir: gitRepo.path,
        ),
      );

      final missing = toolResult(
        await callTool(passingHandler(), 'task_review', arguments: {'task_id': 'nope', 'action': 'accept'}),
      );
      final wrongStatus = toolResult(
        await callTool(passingHandler(), 'task_review', arguments: {'task_id': 'draft-1', 'action': 'accept'}),
      );
      final conflict = toolResult(
        await callTool(conflicted, 'task_review', arguments: {'task_id': 'conflict-1', 'action': 'accept'}),
      );

      expect([missing['isError'], wrongStatus['isError'], conflict['isError']], [isTrue, isTrue, isTrue]);
      expect(resultPayload(missing)['reason'], 'not_found');
      expect(resultPayload(wrongStatus)['reason'], 'invalid_status');
      expect(resultPayload(wrongStatus)['current_status'], 'draft');
      expect(resultPayload(conflict)['reason'], 'merge_conflict');
      expect(resultPayload(conflict)['conflicting_files'], ['lib/a.dart', 'lib/b.dart']);

      expect((await tasks.get('draft-1'))!.status, TaskStatus.draft);
      expect((await tasks.get('conflict-1'))!.status, TaskStatus.review);
    });
  });

  group('S07 task_list enumerates tasks with full IDs and honours its filters', () {
    setUp(() async {
      await repo.insert(_task(id: 'task-review', status: TaskStatus.review, createdAt: DateTime.utc(2026, 1, 1)));
      await repo.insert(_task(id: 'task-queued', status: TaskStatus.queued, createdAt: DateTime.utc(2026, 1, 2)));
      await repo.insert(_task(id: 'task-draft', status: TaskStatus.draft, createdAt: DateTime.utc(2026, 1, 3)));
    });

    List<String> ids(Map<String, dynamic> payload) =>
        (payload['tasks'] as List).cast<Map<String, dynamic>>().map((task) => task['task_id'] as String).toList();

    test('unfiltered and status-filtered calls each return exactly the matching tasks', () async {
      final handler = passingHandler();

      final all = resultPayload(toolResult(await callTool(handler, 'task_list')));
      final byStatus = resultPayload(toolResult(await callTool(handler, 'task_list', arguments: {'status': 'review'})));

      expect(ids(all).toSet(), {'task-review', 'task-queued', 'task-draft'});
      expect(all['truncated'], isFalse);
      expect(ids(byStatus), ['task-review']);
    });

    test('the declared maximum bounds the listing and reports the truncation', () async {
      final payload = resultPayload(toolResult(await callTool(passingHandler(), 'task_list', arguments: {'limit': 2})));

      expect(ids(payload), hasLength(2));
      expect(payload['truncated'], isTrue);
    });

    test('an unknown filter value and an over-maximum limit are refused, not silently ignored', () async {
      final handler = passingHandler();

      final unknownStatus = toolResult(await callTool(handler, 'task_list', arguments: {'status': 'archived'}));
      final unknownType = await callTool(handler, 'task_list', arguments: {'type': 'gardening'});
      final overLimit = toolResult(await callTool(handler, 'task_list', arguments: {'limit': 10000}));

      for (final result in [unknownStatus, overLimit]) {
        expect(result['isError'], isTrue);
        expect(resultPayload(result)['reason'], 'invalid_request');
      }
      expect((unknownType['error'] as Map<String, dynamic>)['code'], -32602);
    });
  });

  group('S11 negative control: a guard block refuses each of the four tools with no side effect', () {
    test('all four are JSON-RPC successes carrying isError, with one deny entry each and no state change', () async {
      await repo.insert(_task(id: 'guarded-1', status: TaskStatus.review, createdAt: DateTime.utc(2026, 1, 1)));
      final handler = handlerWith(
        chain: GuardChain(guards: [FakeGuard.block('mcp task tools disabled')]),
        sink: audit,
      );

      const argumentsByTool = <String, Map<String, dynamic>>{
        'task_create': {'title': 'Blocked', 'description': 'Blocked'},
        'task_review': {'task_id': 'guarded-1', 'action': 'accept'},
        'task_list': <String, dynamic>{},
        'review_list': <String, dynamic>{},
      };

      for (final name in _taskToolNames) {
        final result = toolResult(await callTool(handler, name, arguments: argumentsByTool[name]!));
        expect(result['isError'], isTrue, reason: '$name must refuse as a tool error, not a protocol error');
        expect(resultText(result), 'mcp task tools disabled');
      }

      expect(
        audit.entries.map((entry) => entry.tool).toList(),
        _taskToolNames,
        reason: 'one deny entry per call, naming the tool the seam refused',
      );
      expect(audit.entries.map((entry) => entry.decision).toSet(), {'deny'});

      expect(await tasks.list(), hasLength(1));
      expect((await tasks.get('guarded-1'))!.status, TaskStatus.review);
    });
  });

  group('a chat turn reaches the task tools only through the admin rule its chat twin applies', () {
    TurnProvenance chatTurn({String? sender, bool delegated = false}) => TurnProvenance.channel(
      channelType: ChannelType.googlechat,
      sessionKey: SessionKey.groupShared(
        channelType: 'googlechat',
        groupId: 'spaces/AAA',
        threadId: 'spaces/AAA/threads/T1',
      ),
      threadId: 'spaces/AAA/threads/T1',
      admittingRow: const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, 'spaces/AAA'),
      recipientId: 'spaces/AAA',
      senderId: sender,
      delegated: delegated,
    );

    McpProtocolHandler handlerFor(TurnProvenance? turn) {
      final handler = passingHandler();
      return turn == null ? handler : handler.forCaller(harnessRunning(() => turn));
    }

    Iterable<AuditEntry> gateEntries() => gateAudit.entries.where((e) => e.guard == 'TaskReviewGate');

    setUp(() async {
      adminSenders = ['users/admin'];
      final origin = testWorkOrigin(ChannelType.googlechat, 'spaces/AAA', threadId: 'spaces/AAA/threads/T1');
      await repo.insert(_task(id: 'gate-1', status: TaskStatus.review, origin: origin));
    });

    for (final (action, feedback) in [('accept', null), ('reject', null), ('push_back', 'Add tests')]) {
      test(
        'task_review $action from a non-admin sender is refused and audited, and the task stays in review',
        () async {
          final result = toolResult(
            await callTool(
              handlerFor(chatTurn(sender: 'users/member')),
              'task_review',
              arguments: {'task_id': 'gate-1', 'action': action, 'feedback': ?feedback},
            ),
          );

          expect(result['isError'], isTrue);
          expect(resultPayload(result)['reason'], 'not_admin');
          expect((await tasks.get('gate-1'))!.status, TaskStatus.review);
          expect(gateEntries().map((e) => (e.hook, e.tool, e.decision, e.verdict, e.channel, e.peerId)), [
            ('tool', 'task_$action', 'deny', 'block', 'googlechat', 'users/member'),
          ]);
        },
      );
    }

    test('task_review from an admin sender reviews the task and audits the decision', () async {
      final result = toolResult(
        await callTool(
          handlerFor(chatTurn(sender: 'users/admin')),
          'task_review',
          arguments: {'task_id': 'gate-1', 'action': 'accept'},
        ),
      );

      expect(result['isError'], isNull);
      expect(resultPayload(result)['status'], 'accepted');
      expect(gateEntries().map((e) => (e.tool, e.decision, e.verdict, e.peerId)), [
        ('task_accept', 'allow', 'pass', 'users/admin'),
      ]);
    });

    test('task_review from a chat turn carrying no sender is refused where admin_senders is set', () async {
      final result = toolResult(
        await callTool(handlerFor(chatTurn()), 'task_review', arguments: {'task_id': 'gate-1', 'action': 'accept'}),
      );

      expect(resultPayload(result)['reason'], 'not_admin');
      expect((await tasks.get('gate-1'))!.status, TaskStatus.review);
    });

    test('a delegated turn never reviews a task, even for an admin requester', () async {
      final result = toolResult(
        await callTool(
          handlerFor(chatTurn(sender: 'users/admin', delegated: true)),
          'task_review',
          arguments: {'task_id': 'gate-1', 'action': 'accept'},
        ),
      );

      expect(result['isError'], isTrue);
      expect(resultPayload(result)['reason'], 'needs_chat_turn');
      expect((await tasks.get('gate-1'))!.status, TaskStatus.review);
      expect(
        gateAudit.entries.map((e) => (e.guard, e.hook, e.tool, e.decision, e.verdict, e.channel, e.peerId, e.reason)),
        [
          (
            'TaskReviewGate',
            'tool',
            'task_accept',
            'deny',
            'block',
            'googlechat',
            'users/admin',
            'delegated work never stands in for a human (task gate-1)',
          ),
        ],
        reason: 'the refusal writes exactly one entry, naming the task like every other TaskReviewGate entry',
      );
    });

    test('a web turn and a caller with no turn review as before, gated by nothing', () async {
      await repo.insert(_task(id: 'gate-2', status: TaskStatus.review));

      final web = toolResult(
        await callTool(
          handlerFor(const TurnProvenance.web()),
          'task_review',
          arguments: {'task_id': 'gate-1', 'action': 'accept'},
        ),
      );
      final bare = toolResult(
        await callTool(handlerFor(null), 'task_review', arguments: {'task_id': 'gate-2', 'action': 'reject'}),
      );

      expect(resultPayload(web)['status'], 'accepted');
      expect(resultPayload(bare)['status'], 'rejected');
      expect(gateAudit.entries, isEmpty);
    });
  });

  group('task_review records the agent or the MCP client as its resolver', () {
    late FeedbackRecordingTaskService recording;

    TurnProvenance chatTurn(String sender) => TurnProvenance.channel(
      channelType: ChannelType.googlechat,
      sessionKey: SessionKey.groupShared(channelType: 'googlechat', groupId: 'spaces/AAA'),
      recipientId: 'spaces/AAA',
      admittingRow: const AllowlistRowRef(ChannelType.googlechat, AllowlistKind.group, 'spaces/AAA'),
      senderId: sender,
    );

    McpProtocolHandler handlerAs(McpCaller caller, {MergeExecutor? mergeExecutor}) =>
        passingHandler(mergeExecutor: mergeExecutor).forCaller(caller);

    final client = McpCaller(identity: () => const McpCallerIdentity(authorityId: 'client-42'));

    (ReviewFeedbackResolution, ReviewResolverKind, String, String?, String) fields(ReviewFeedback row) =>
        (row.resolution, row.resolver.kind, row.resolver.surface, row.resolver.id, row.text);

    setUp(() async {
      await tasks.dispose();
      tasks = recording = FeedbackRecordingTaskService(repo);
      adminSenders = ['users/123'];
      await repo.insert(
        _task(id: 'review-1', status: TaskStatus.review, origin: testWorkOrigin(ChannelType.googlechat, 'spaces/AAA')),
      );
      await repo.insert(_task(id: 'review-2', status: TaskStatus.review));
    });

    test('a chat-turn push-back is the agent on the turn channel as its sender, with the feedback text', () async {
      final result = toolResult(
        await callTool(
          handlerAs(harnessRunning(() => chatTurn('users/123'))),
          'task_review',
          arguments: {'task_id': 'review-1', 'action': 'push_back', 'feedback': 'Split the migration'},
        ),
      );

      expect(result['isError'], isNull, reason: resultText(result));
      expect(fields(recording.handed.single!), (
        ReviewFeedbackResolution.pushBack,
        ReviewResolverKind.agent,
        'googlechat',
        'users/123',
        'Split the migration',
      ));
    });

    test('a turn-less client accept is mcp on mcp, as its authority id', () async {
      final result = toolResult(
        await callTool(handlerAs(client), 'task_review', arguments: {'task_id': 'review-2', 'action': 'accept'}),
      );

      expect(resultPayload(result)['status'], 'accepted');
      expect(fields(recording.handed.single!), (
        ReviewFeedbackResolution.accept,
        ReviewResolverKind.mcp,
        'mcp',
        'client-42',
        '',
      ));
    });

    test('a chat sender outside a non-empty admin list is refused and hands no row', () async {
      final result = toolResult(
        await callTool(
          handlerAs(harnessRunning(() => chatTurn('users/456'))),
          'task_review',
          arguments: {'task_id': 'review-1', 'action': 'accept'},
        ),
      );

      expect(resultPayload(result)['reason'], 'not_admin');
      expect(recording.handed, isEmpty);
      expect((await tasks.get('review-1'))!.status, TaskStatus.review);
    });

    test('an accept meeting an execution-surface hold answers review_required and hands no row', () async {
      final gitRepo = await initGitRepo();
      addTearDown(() => gitRepo.delete(recursive: true));
      await runGit(['checkout', '-b', 'feature'], workingDirectory: gitRepo.path);
      File('${gitRepo.path}/.mcp.json').writeAsStringSync('{}');
      await repo.insert(
        _task(
          id: 'surface',
          status: TaskStatus.review,
          worktreeJson: {'branch': 'feature', 'path': gitRepo.path, 'createdAt': '2026-01-01T00:00:00Z'},
        ),
      );
      final merge = RecordingMergeExecutor(
        result: const MergeSuccess(commitSha: 'unused', commitMessage: 'unused'),
        projectDir: gitRepo.path,
      );

      final result = toolResult(
        await callTool(
          handlerAs(client, mergeExecutor: merge),
          'task_review',
          arguments: {'task_id': 'surface', 'action': 'accept'},
        ),
      );

      expect(resultPayload(result)['reason'], 'review_required');
      expect(recording.handed, isEmpty);
      expect((await tasks.get('surface'))!.status, TaskStatus.review);
    });

    test('an accept whose row cannot be written answers action_failed and leaves the task in review', () async {
      recording.failures = 1;

      final result = toolResult(
        await callTool(handlerAs(client), 'task_review', arguments: {'task_id': 'review-2', 'action': 'accept'}),
      );

      expect(resultPayload(result)['reason'], 'action_failed');
      expect((await tasks.get('review-2'))!.status, TaskStatus.review);
    });
  });

  group('the declared argument contract is enforced for every tool', () {
    setUp(() async {
      await repo.insert(_task(id: 'arg-1', status: TaskStatus.review));
    });

    // One row per validator branch the four schemas can reach: a missing
    // required property, a wrong declared type, a blank string, and each
    // integer bound. The seam only rejects arguments the schema does not name.
    const cases = <({String tool, Map<String, dynamic> arguments, String message})>[
      (tool: 'task_create', arguments: {'description': 'no title'}, message: 'title is required'),
      (tool: 'task_review', arguments: {'action': 'accept'}, message: 'task_id is required'),
      (
        tool: 'task_create',
        arguments: {'title': 'T', 'description': 'D', 'auto_start': 'yes'},
        message: 'auto_start must be a boolean',
      ),
      (tool: 'task_list', arguments: {'limit': '10'}, message: 'limit must be an integer'),
      (tool: 'task_list', arguments: {'limit': 0}, message: 'limit must be at least 1'),
      (tool: 'task_list', arguments: {'limit': 201}, message: 'limit must be at most 200'),
      (
        tool: 'task_create',
        arguments: {'title': '   ', 'description': 'D'},
        message: 'title must be a non-empty string',
      ),
      (
        tool: 'task_review',
        arguments: {'task_id': 'arg-1', 'action': 'approve'},
        message: 'action must be one of: accept, reject, push_back',
      ),
    ];

    for (final testCase in cases) {
      test('${testCase.tool}: ${testCase.message}', () async {
        final handler = passingHandler();

        final result = toolResult(await callTool(handler, testCase.tool, arguments: testCase.arguments));

        expect(result['isError'], isTrue);
        expect(resultPayload(result)['reason'], 'invalid_request');
        expect(resultPayload(result)['message'], testCase.message);
        // Fail-closed means the refused call also left nothing behind.
        expect(await tasks.list(), hasLength(1));
        expect((await tasks.get('arg-1'))!.status, TaskStatus.review);
      });
    }
  });

  group('read/write classification and closed schemas', () {
    test('the two mutating tools are write-classified and the two listings are read-classified', () {
      final handler = passingHandler();

      expect(handler.toolAccess, containsPair('task_create', McpToolAccess.write));
      expect(handler.toolAccess, containsPair('task_review', McpToolAccess.write));
      expect(handler.toolAccess, containsPair('task_list', McpToolAccess.read));
      expect(handler.toolAccess, containsPair('review_list', McpToolAccess.read));
    });

    test('no schema property in any of the four can reach a host decision', () {
      final tools = <McpTool>[
        TaskCreateTool(tasks: tasks),
        TaskReviewTool(reviews: reviewService(), isAdmin: (_) => true),
        TaskListTool(tasks: tasks),
        ReviewListTool(tasks: tasks),
      ];
      const hostOwned = {
        'security_profile',
        'container_profile',
        'mount',
        'mounts',
        'provider',
        'model',
        'max_tokens',
        'token_budget',
        'created_by',
        'principal',
        'config_json',
      };

      expect(tools.map((tool) => tool.name).toList(), _taskToolNames);
      for (final tool in tools) {
        final schema = tool.inputSchema;
        expect(schema['additionalProperties'], false, reason: '${tool.name} must declare a closed schema');
        expect((schema['properties'] as Map).keys.toSet().intersection(hostOwned), isEmpty, reason: tool.name);
      }
    });
  });
}
